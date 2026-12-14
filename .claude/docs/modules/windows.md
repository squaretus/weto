# Windows (Rust bridge, WinUI 3 app, installer)

## Purpose
Windows-версия weto: адаптеры к Windows API за трейтами `weto-sys`, мост на C ABI с JSON
и приложение на C# WinUI 3 поверх него, установщик Inno Setup и самообновление. Охрана — те же
крейты, что у Linux (`weto-core`, `weto-config`, `weto-sys`, `weto-guard`, `weto-update`,
path-зависимости на `linux/crates/*`). Всё состояние живёт в Rust, C# получает готовые строки
и тон и шлёт команды — третья копия логики разошлась бы с двумя другими там, где голден-фикстуры
её не видят.

## Key files
Отдельный Cargo workspace `windows/crates` (`Cargo.toml`, свой `Cargo.lock`), `windows-sys 0.61`
плюс `windows-link 0.2`; `.cargo/config.toml` — CRT статически (`+crt-static` для msvc).

| Crate | File | Responsibility |
|---|---|---|
| `weto-sys-windows` | `process_table.rs` | чистый разбор буфера `NtQuerySystemInformation`: свои `#[repr(C)]` по раскладке phnt; `trusted_parents`, `is_suspended`, `is_alive` |
| `weto-sys-windows` | `process_registry.rs` | `NtProcessRegistry` (`ProcessRegistryReading`): один снимок на проход, путь и командная строка с кэшем по `(pid, CreateTime)` |
| `weto-sys-windows` | `process_signaler.rs` | `WindowsProcessSignaler` (с состоянием, `::default()`): Stop → `NtSuspendProcess`, повторный Stop своему → дозаморозка идущих потоков; Resume → `NtResumeProcess`, Kill → `TerminateProcess`, строго в порядке списка |
| `weto-sys-windows` | `target_resolver.rs` | чистый `WindowsTargetResolver`: канонизация пути, `PATH` + `PATHEXT`, ярлык `.lnk` → программа, npm-шим `.cmd` → скрипт, вид по заголовку `MZ`; `settings_target_now` |
| `weto-sys-windows` | `shortcut.rs` | разбор `.lnk` (MS-SHLLINK): блок переменных окружения, `LocalBasePath`, `RELATIVE_PATH` |
| `weto-sys-windows` | `interfaces.rs`, `network_events.rs` | `AdapterInterfaces` (`GetAdaptersAddresses`, имя = `FriendlyName`); `IpHelperEventSource` (`Notify*Change*` → канал) |
| `weto-sys-windows` | `secret_store.rs`, `autostart.rs` | `CredentialStore` (target `com.weto.ipinfo` — токен; `com.weto.ip-service-secrets` — значения секретных заголовков сервисов адреса, одной записью JSON); `RunKeyAutostart` (значение `Weto` в `HKCU\…\Run`) |
| `weto-sys-windows` | `power.rs`, `clock.rs`, `ntdll.rs` | `keep_full_speed`; `local_hms`, `utc_offset(at)` (смещение пояса на сам момент — для дат журнала), `os_version`; `Nt*`/`Rtl*` через `windows_link::link!` |
| `weto-ffi` | `view.rs` | чистые `StatusView` / `SettingsView` / `JournalView` (camelCase JSON); `sample_status` — образец паузы для скриншотов |
| `weto-ffi` | `command.rs` | чистый `Command` (JSON с тегом `command`) и `apply_to_settings` |
| `weto-ffi` | `update.rs` | `SetupInstaller` (`UpdateInstalling`; подпись релиза до загрузки, сумма до запуска), `UpdateView` (баннер, окно, плитка подвала), `sample_update` |
| `weto-ffi` | `ip_services.rs` | чистые строки карточки «Сервисы адреса», проверка сервиса перед добавлением, правки списка; решения — в `weto_core::ip_service` и методах `Settings`, сюда приходят границы (Credential Manager, `HttpIpChecker`) параметрами |
| `weto-ffi` | `uninstall.rs` | чистые `confirm_resumed` (6×300 мс), `check_view`, `confirmation` — тексты из `weto_core::presentation` |
| `weto-ffi` | `app.rs` | `WindowsApp` (cfg windows) — аналог `weto-app/src/state.rs`: охрана, `Updates`, команды, журнал, удаление |
| `weto-ffi` | `abi.rs` | `extern "C"` функции моста (cfg windows), `cdylib` + `rlib` |
| `weto-icons` | `main.rs` | бинарник сборки: `Weto.ico` и `tray-{guarded,pending,killed,disabled}.ico` из `shared/icon`, рендер — `linux/crates/weto-tray/src/icon.rs` через `#[path]` |

Приложение `windows/app/Weto/` (`Weto.csproj`: .NET 10, Windows App SDK 2.6.5, неупакованное,
self-contained, `win-x64`/`win-arm64`; `app.manifest` — `asInvoker`, PerMonitorV2; `global.json`):

| File | Responsibility |
|---|---|
| `App.xaml.cs` | точка входа: мьютекс экземпляра, мост, трей, такт 1 с, режимы `--uninstall` / `--uninstall-cleanup`, флаги `--show-*` для CI |
| `Bridge/Native.cs`, `WetoBridge.cs`, `Views.cs` | `LibraryImport` из `weto_ffi.dll`, обёртка моста, DTO видов |
| `Tray/TrayIcon.cs` | значок на `Shell_NotifyIcon` со скрытым окном верхнего уровня (не `HWND_MESSAGE`: тому не приходят `TaskbarCreated` и `WM_ENDSESSION`); пересоздаётся по `TaskbarCreated`, неудавшийся `NIM_ADD` повторяется тактом; ЛКМ — попап, ПКМ — «Проверить сейчас» / «Настройки» / «Выход» |
| `Notifications.cs` | `AppNotificationManager`; щелчок открывает попап |
| `StatusWindow.cs` | попап у трея: без рамки и заголовка, поверх всех, не в переключателе, прячется по потере фокуса; перетаскивается за любое место, кроме кнопок, и открывается там, куда поставили; баннер обновления |
| `SettingsWindow.cs` | окно с сегментами «Настройки» / «Журнал», карточки и подвал с плиткой обновления; «Удалить приложение…» |
| `SettingsWindow.IpServices.cs` | карточка «Сервисы адреса» сразу после «Сеть и гео»: только рисует строки и форму из `SettingsView`, проверка и правки идут командами моста; та же раскладка и те же тексты, что на macOS и Linux |
| `UpdateWindow.cs`, `DialogWindow.cs` | окно обновления; диалог с двумя исходами (своё окно, а не `ContentDialog`: у `--uninstall` других окон нет) |
| `Ui/Components.cs` | компоненты дизайн-системы, `Banner`, `TileButton`, `FitToPanel` |
| `Themes/Tokens.{Dark,Light}.xaml` | генерируются `shared/tools/gen-tokens --out-xaml-dir` — руками не править |

Установка: `windows/installer/weto.iss` (Inno Setup 6). Сборка: `windows/scripts/build.sh <версия>
<x86_64|aarch64>` (Git Bash на Windows): мост с `WETO_VERSION`, `weto-icons` в `Assets/`,
`dotnet publish` → `windows/app/out/<arch>/`, ISCC → `windows/app/out/release_build/weto-<v>-<arch>-windows-setup.exe`.
Проверки: `windows/scripts/tests/{screenshot,installer-contract}.ps1`.

## Entry points
- `weto_start(WetoCallbacks{context, notify}) → *mut Weto` — null, если не поднялось
- `weto_view(weto, kind) → *mut c_char` — `status`, `settings`, `journal`, `update`, `uninstall-confirmation`, образцы `status-sample` / `update-sample`; null — неизвестный вид или сбой
- `weto_command(weto, json) → *mut c_char` — всегда `{"ok":true,"value":…}` или `{"ok":false,"error":"…"}`
- `weto_uninstall_check() → *mut c_char` — без запуска охраны: `{"standing":N,"dialog":{…}|null}`; null — сбой
- `weto_uninstall_cleanup() → *mut c_char` — токен и автозапуск: `{"ok":true}` / `{"ok":false,"error":…}`
- `weto_free_string(text)` — единственный способ освободить строку моста
- `weto_stop(weto)` — штатный выход: продолжение стоящих по учёту, конец охраны
- `Weto.exe --uninstall` / `--uninstall-cleanup` — зовёт только деинсталлятор

## Dependencies
- Crates: `weto-core`, `weto-config`, `weto-sys`, `weto-guard`, `weto-update` из `linux/crates` (path)
- OS: ntdll, IP Helper, Credential Manager, реестр HKCU, `SetProcessInformation`, `Shell_NotifyIcon`
- Runtime: Windows App SDK внутри поставки (self-contained), CRT моста статический
- External API: гео-сервисы через общий `HttpGeoProbe` (ureq); GitHub Releases `squaretus/weto`
- Paths: `Paths::from_windows_env` — `%APPDATA%\weto\config.toml`, журналы и учёт в `%LOCALAPPDATA%\weto`, кэш обновлений `%LOCALAPPDATA%\weto\cache\updates`

## Contracts that differ from Linux
- **Родитель — по времени создания.** `windows-sys` прячет родителя и `CreateTime` в `Reserved`,
  поэтому структуры свои. Pid переиспользуются, а родитель не обнуляется при его смерти:
  `trusted_parents` обнуляет родителя, которого нет в снимке или который создан позже ребёнка.
- **Состояние «стоит» — по потокам.** `is_suspended`: потоки есть и все `Waiting(5)` с `WaitReason`
  `Suspended(5)` или `WrSuspended(12)`. Процесс без потоков — завершившийся, но удерживаемый
  чьим-то handle: `is_alive` его отбрасывает.
- **Идентичность читается раз за жизнь процесса** (`QueryFullProcessImageNameW`, командная строка
  классом 60 → `CommandLineToArgvW`), кэш по `(pid, CreateTime)`; неоткрывшийся процесс в кэш
  не попадает и пробуется снова.
- **Job control нет.** `process_group`, `terminal_foreground_group`, `terminal_device` — нули:
  шелла в плане паузы нет, `NoTerminalModes` / `NoForegroundReturn`. Совет в диалоге удаления —
  Монитор ресурсов вместо `fg`.
- **Стоп идемпотентен, как SIGSTOP, хотя приостановка Windows считается.** Каждый
  `NtSuspendProcess` — +1 к счётчику каждого потока, а `ProcessEnforcer::pause` досылает стоп раз
  в 250 мс записи учёта, которая выглядит не стоящей. Так выглядит и наша же стоящая: поток,
  родившийся в приостановленном процессе (пул потоков под завершения I/O), приостановку
  не наследует. Поэтому сигнальщик помнит своих (`held`: pid → `CreateTime`), повторный стоп
  своему дозамораживает только потоки со счётчиком 0 (Toolhelp, `SuspendThread`, лишний слой
  снимает `ResumeThread`), а Resume/Kill/исчезновение стирают память. У каждого потока ровно одна
  наша приостановка — одного `NtResumeProcess` хватает, и после падения weto тоже.
  [bugs/windows-target-frozen-by-stacked-suspensions](../bugs/windows-target-frozen-by-stacked-suspensions.md).
- **«Процесса нет» приходит и как ACCESS_DENIED** (`OpenProcess` → `5`): сигнальщик спрашивает
  `GetExitCodeProcess` и для вышедшего отдаёт `PROCESS_GONE` (87). Pid `0` отвергается.
- **Разрешение цели.** Абсолютный путь канонизируется (префикс `\\?\` срезается). Голое имя —
  по `PATH` с `PATHEXT`, а вдобавок оно имя программы: `Binary`-правило `Claude` или `claude.exe`
  совпадает с любым `…\claude.exe` без учёта регистра, как `taskkill /IM`
  (`path_text::names_program` в `process::matches_paths`, только под `cfg!(windows)`). Путь
  значит один файл — и ту же программу соседней версии, если версия стоит в каталоге
  (`same_program_across_versions`, [linux-guard](linux-guard.md)); `Script` голым именем не совпадает. Так добавляются приложения из Microsoft
  Store (MSIX): ярлыка `.lnk` в «Пуске» у них нет — «Выбрать…» их не предложит, — а
  `C:\Program Files\WindowsApps\<Пакет>_<версия>_…\` закрыт и меняет имя с каждой версией.
  npm-шим `.cmd` разбирается до скрипта (`Script`, совпадение по argv node);
  прочие `.bat`/`.cmd` — скрипт, процесс которого `cmd /c "путь"`. Ярлык `.lnk` разбирается
  до программы (`shortcut.rs`, без COM) при каждом разрешении, как `.desktop` на Linux.
- **Имена интерфейсов — `FriendlyName`** и у `if-addrs`, и у `AdapterInterfaces`.
- **События сети живут до конца процесса:** контекст обратного вызова IP Helper отдан ядру навсегда.
- **Автозапуск — одно значение `Weto` в `Run`**, путь — `Paths::launcher`
  (`%LOCALAPPDATA%\Programs\weto\Weto.exe`, туда же ставит установщик). Ключа `Run` на свежем
  профиле может не быть: `enable` его создаёт, `disable` отсутствие принимает за выполненное.
- **Отказ от троттлинга** (`ProcessPowerThrottling`, `EXECUTION_SPEED | IGNORE_TIMER_RESOLUTION`)
  до первого такта — тот же класс проблемы, что App Nap на macOS.

## The bridge: ABI and JSON
- Строки — UTF-8 с нулём; каждая функция под `catch_unwind`: паника → `{"ok":false,"error":"сбой внутри Weto"}` или null.
- Охрана стартует в `weto_start` — с процессом, а не с окном (урок `MenuBarExtra`). Там же поток
  `weto-updates` применяет находки `UpdateScheduler`.
- `notify(context, json)` с `{"title","body"}` зовётся с потока охраны — переносить на UI-поток обязан C#
  (`App` переносит через `DispatcherQueue`: медленная платформа уведомлений не задерживает такт).
- `setToken` получает текст поля как есть; что сохранять, решает `presentation::token_to_save` в мосте.
- `StatusView`: `title`, `tone` (`guarded|pending|killed|disabled`), `explanation`, `probing`,
  `readout`, `permissionFailure`, `targets` (null — целей нет) с `pills[…countdown…]`, `notice*`.
- `SettingsView`: цели, `vpnApp`, `blocked`, `allowed`, `pauseCeiling(s)`, `theme`, `tokenSet`, `autostart`,
  `ipServices` (строки карточки, согласие, подсказки `hints.*` из `weto_core::ip_service`). `TickView`
  несёт `ipServices[{id, last}]` — последний ответ каждого сервиса без сборки вида настроек. Охрана
  Windows — тот же `GuardController`, что у Linux, с `HttpIpChecker` и секретами из Credential Manager;
  адрес спрашивается у активных сервисов, а ipinfo — по правилам
  [decisions/ip-address-services](../decisions/ip-address-services.md).
  Строится на открытие и правку окна: читает Credential Manager и ищет каждую цель по `PATH`.
- `TickView` (вид `tick`): `theme` и `running[{entry, running}]` — всё, что такт спрашивает каждую
  секунду, без сборки вида настроек.
- `FooterView.version` — «версия X» из `current_version()` моста, как подвал Linux.
- `JournalView`: строка на эпизод, не больше `VISIBLE_LIMIT`, `limitCaption`; даты — `utc_offset` на момент записи.
- Команды охраны: `probeNow`, `addTarget`, `removeTarget`, `setVpnApp`, `clearVpnApp`, `addGeoEntry`,
  `removeGeoEntry`, `setPauseCeiling`, `setTheme`, `setToken`, `clearToken`, `setAutostart`,
  `exportJournal`, `clearJournal`, `confirmResumed`. Сервисы адреса: `testIpService{url, jsonField,
  headers}` (один запрос к ещё не добавленному сервису, до пяти секунд в сети — не из потока
  интерфейса), `addIpService{name, url, jsonField, headers}`, `removeIpService{id}`,
  `setIpServiceEnabled{id, enabled}`; заголовок — `{name, value, secret}`, значение секретного идёт
  только в Credential Manager. Нужны секреты или сеть — `apply_to_settings` их не исполняет
  (`None`), исполняет приложение; переключатель правит настройки с общим отказом
  (`LAST_ACTIVE_TEXT` для последнего активного). Обновления: `checkUpdates` (value `true` — находка
  уже есть, открыть окно; иначе начата проверка), `installUpdate`, `skipUpdate`,
  `remindLater{interval: oneHour|threeHours|sixHours}`, `dismissUpdate` (крестик — 3 ч), `setAutoInstall{enabled}`.
- `apply_to_settings` правит `SharedSettings` так же, как окно Linux (ревизия, `edit_untracked` для
  потолка, отказ проверяется до правки).

## The app (C#, WinUI 3)
- Один процесс: мьютекс `Local\com.weto.app`; второй экземпляр будит первый событием
  `Local\com.weto.app.show` (тот показывает попап — как повторный запуск на Linux) и выходит.
  Такт `DispatcherQueueTimer` раз в 1 с опрашивает виды моста (как Linux): значок и подсказка
  трея по тону и заголовку, открытые окна, баннер, тема.
- **`DispatcherShutdownMode = OnExplicitShutdown`.** Умолчание WinUI — выход по закрытию
  последнего окна; попап создаётся лениво, и крестик на окне настроек, открытом из трея, кончал
  процесс без `weto_stop` — цели на паузе оставались стоять. Выход только через `Quit()`/`Exit()`.
- Охрана останавливается ровно раз (`StopGuard`, `Interlocked.Exchange`): из `Quit()`, из
  `Application.UnhandledException` и `AppDomain.UnhandledException` (исключение процесс роняет,
  но `weto_stop` продолжает стоящие), из `WM_ENDSESSION` (конец сеанса — штатный выход, как
  SIGTERM у Linux).
- Попап: шапка (щит, заголовок, «Проверить», «Настройки») переживает пересборки, пока не сменились
  тон, заголовок или проба, — на паузе тело меняется каждую секунду, и пересозданная кнопка
  теряла нажатие. Щелчок по значку в 400 мс после того, как потеря фокуса спрятала попап, — закрытие.
- Попап перетаскивается за любое место, кроме кнопок (нажатие на кнопку до корня не доходит):
  смещение — по `GetCursorPos`, а не по точке относительно окна, которая едет вместе с ним;
  порог 4 пикселя отличает перетаскивание от щелчка. Место запоминается до выхода из Weto
  (в памяти) и держится по левому верхнему углу; выросший попап сдвигается целиком в рабочую
  область экрана. Не перетаскивали — над треем, как раньше.
- Тема — подмена `MergedDictionaries[1]` (0 — `XamlControlsResources`) на `Tokens.{Dark,Light}.xaml`;
  системе не следует, как на других платформах. Встроенные элементы (поля, тумблеры, меню) следуют
  `RequestedTheme` корня каждого окна — `App.ElementTheme`, его ставят все окна при сборке, а смена
  темы перестраивает попап, настройки, окно обновления и открытые диалоги.
- Уведомления: подписка на `NotificationInvoked` обязана идти до `Register()` — иначе щелчок поднимет второй процесс.
  Нет регистрации — охрана работает как прежде.
- **`FitToPanel`:** у WinUI нет «размера по содержимому», а `ResizeClient` у окна без заголовка
  считает внешний размер так, будто заголовок есть, — под панелью оставалась полоса. Поэтому
  подгонка по факту: корень — вся клиентская область, внешний размер правится на разницу
  корня и панели; панель — `VerticalAlignment.Top`.
- Иконки и мост в репозиторий не кладутся: `Assets/*.ico` делает `weto-icons`, `weto_ffi.dll`
  берётся из `windows/crates/target/<triple>/<profile>/`.

### The UI is a port, not a redesign
Окна повторяют Linux (а через него macOS) поэлементно и дословно; тексты пояснений,
подтверждения закрытия и маска токена — из `weto_core::presentation`, а не копиями.
Таблица — весь список отличий от Linux; отличие не из неё — дефект.

| Linux | Windows | Почему |
|---|---|---|
| попап — обычное окно «Weto» | безрамочное окно над треем, прячется при потере фокуса; перетаскивается за тело, как окно Linux за шапку | Windows отдаёт координаты трея и разрешает самопозиционирование |
| «Выбрать…» — `Gtk.FileDialog` в каталоге приложений XDG; цель — ярлык `.desktop` | `IFileOpenDialog` в меню «Пуск» пользователя; цель — ярлык `.lnk` (`shortcut.rs`), диалог с `FOS_NODEREFERENCELINKS` | пикер Windows App SDK разыменовывает ярлык и отдал бы `.exe` |
| значок плашки — `Icon=` ярлыка | `IconLocation` ярлыка с индексом, без него — программа ярлыка (`shortcut::icon`, `ExtractIconExW`) | на сам `.lnk` оболочка накладывает стрелку |
| второй диалог «Нужен файл программы» для Steam и flatpak | нет | игры Steam в «Пуске» — `.url`, а не `.lnk`; фильтр диалога их не предлагает |
| «Вернуть в терминал», «в фоне», `fg` через tmux/screen | нет | job control в консоли Windows нет; приостановленная цель из фона не уходит |
| пример в пояснении цели — `nano`, `/usr/bin/curl` | `claude`, `C:\Program Files\Git\bin\git.exe` | `TARGET_ENTRY_HINT` под `cfg!(windows)` |
| голое имя не в `PATH` — «не найдено по имени — укажите полный путь к файлу» | «по имени программы: Claude.exe» (`target_description`) | на Windows голое имя — имя программы, и процесс по нему узнаётся |
| значки темы иконок | Segoe Fluent Icons | системный набор |
| «Запускать при входе в систему» — XDG autostart | ключ `HKCU\…\Run` | тот же текст, своя механика |

Скрипты `.bat`/`.cmd` охраняются по процессу `cmd /c "путь"` (`process::command_processor_script`);
набранный в открытом `cmd` скрипт исполняет сам шелл, отдельного процесса у него нет.

## Self-update
Механизм общий с Linux — `weto_update::updates::Updates` (проверка по расписанию, отсрочки,
пропуск, автоустановка, подсказки подвала); Windows подставляет `SetupInstaller`:
- `ReleaseChecker::with_asset_suffix("-{arch}-windows-setup.exe")`, `arch` — `std::env::consts::ARCH`.
- `install`: `is_trusted_url` (https, `ALLOWED_HOSTS`, свой суффикс) и `names_the_asset` до запроса —
  имя ассета строится из версии тега (`windows_setup_name`: `weto-<v>-<arch>-windows-setup.exe`),
  а не берётся из ответа; затем `signed_checksum` (`SHA256SUMS` + `SHA256SUMS.sig` рядом с ассетом,
  Ed25519 ключом релизов) **до** загрузки, общий `weto_update::installer::download` в кэш,
  `verify_downloaded` (сумма файла равна подписанной; не равна — файл удаляется) **до** запуска, затем
  `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS` (`DETACHED_PROCESS |
  CREATE_NEW_PROCESS_GROUP`). Установщик исполняется сразу, поэтому непроверенный файл запускать нельзя.
  Отказ — «Обновление не прошло проверку подписи: <причина>», как на всех платформах
  ([decisions/release-signing-without-team-id](../decisions/release-signing-without-team-id.md)).
  Файл остаётся в кэше. Ни `setup.exe`, ни `Weto.exe` не подписаны сертификатом (Authenticode).
- **«Installed» = установщик запущен**, не «файлы заменены». `UpdateView.installed` → такт
  приложения делает штатный `Quit()` (стоящие продолжаются); установщик в `PrepareToInstall`
  зовёт старый `Weto.exe --quit` (событие `Local\com.weto.app.quit`, ждёт мьютекс до 20 с),
  затем `WaitForWetoToExit` ждёт исчезновения самого процесса, ставит поверх и поднимает новую
  версию (`[Run]` с `Check: WizardSilent`). Отката, как на Linux, нет.
- **Пока охрана держит цели** (фаза «Пауза» или «Опасно»; стоящие в снимке вне паузы — нет:
  это записи, которые досылки поднять не смогли, и ждать их значило бы ждать вечно), установщик
  скачивается, но запускается только после конца паузы (`guard_holds_targets`, опрос раз
  в секунду): начало установки — штатный выход, а он продолжил бы цели и снял запрет на всё
  время установки. Окно в это время показывает фазу установки. Решение владельца 2026-11-10;
  на Linux не нужно — `exec` подменяет образ, и пауза его переживает.
- Версия — `WETO_VERSION` при сборке моста (`build.sh`); без неё `0.0.0`. Её же берут `app.version`
  выгрузки журнала (`weto-config/src/export.rs`, `option_env!`; `app.platform` там — «Windows»)
  и `diagnostics.appVersion` каждой записи (`weto-guard/src/controller.rs`).

## Install and uninstall
- `weto.iss`: `PrivilegesRequired=lowest`, `{localappdata}\Programs\weto`, ярлык в `{userprograms}`,
  язык только `ru`. **`AppId` постоянный** — по нему обновление находит прежнюю установку; менять нельзя.
- Удаление — то же обязательство, что на macOS и Linux, порядок шагов Inno:
  1. `InitializeUninstall` → `Weto.exe --uninstall`: событие `Local\com.weto.app.quit` просит
     работающий экземпляр выйти штатно, затем ждём его мьютекс (20 с; брошенный мьютекс — тоже
     захват). `weto_uninstall_check`: `shutdown` + `confirm_resumed` 6×300 мс; стоящие — `DialogWindow`
     с текстами `standing_after_uninstall`. Коды: 0 — удалять, 1 — «Не удалять и закрыть Weto»,
     2 — экземпляр не вышел (сообщение), 3 — мост не ответил («Удалить всё равно?»); Weto.exe
     не запускается вовсе — тот же вопрос, сломанная установка не застревает. Вопросы —
     `SuppressibleMsgBox`: молчат только при `/SUPPRESSMSGBOXES`.
  2. `usUninstall` → `Weto.exe --uninstall-cleanup` (`UnregisterAll` уведомлений, токен, ключ `Run`)
     плюс страховочный `RegDeleteValue` значения `Weto`.
  3. `usPostUninstall` → `DelTree` `%APPDATA%\weto`, затем `%LOCALAPPDATA%\weto` (учёт последним).
- Данные трогаются только после `usUninstall`: порядок событий Inno относительно его собственного
  вопроса «удалить?» не подтверждён. Отменённое после проверки удаление поднимает закрытый Weto
  снова (`DeinitializeUninstall`), кроме выбора «Не удалять и закрыть Weto»; тихая установка,
  не дошедшая до `ssPostInstall`, поднимает прежний Weto (`DeinitializeSetup`). Журнал тихой
  установки — `/LOG=` в кэше обновлений (`%LOCALAPPDATA%\weto\cache\updates\setup.log`).
- `PrepareToInstall`: мьютекс занят → `--quit`; затем всегда `WaitForWetoToExit` — WMI
  `Win32_Process WHERE ExecutablePath = {localappdata}\Programs\weto\Weto.exe` раз в 250 мс
  до 30 с (без WMI — пауза 5 с), таймаут — ошибка «Weto не закрылся…». Свободный мьютекс
  не значит, что файлы свободны: `Quit()` отпускает его раньше, чем процесс исчезает. Тем же
  ожиданием `InitializeUninstall` закрывает удаление после `--uninstall` с кодом 0. Метки
  в журнале Inno — ASCII (`weto: no running Weto after check N`), их ищет контракт.
- Кнопка «Удалить приложение…»: подтверждение `uninstall_confirmation`, затем `unins000.exe /SILENT`
  и выход — один путь с удалением из «Параметров». Нет `unins000.exe` рядом (неустановленная копия) —
  отказ текстом.

## Side effects
- Файлы: `config.toml`, `journal.json`, `checks.json`, `stopped.json` через `weto-config`; `setup.exe` в кэше обновлений
- External calls: сервисы адреса (https, без перенаправлений — секретный заголовок не должен уйти на чужой хост),
  гео-сервисы, GitHub Releases API и загрузка ассета вместе с `SHA256SUMS` и `SHA256SUMS.sig`
- Registry: `HKCU\…\Run\Weto`; Credential Manager: `com.weto.ipinfo` и `com.weto.ip-service-secrets`
  (удаление приложения стирает обе записи); регистрация `AppNotificationManager`
- Processes: приостановка, продолжение, завершение чужих процессов; запуск `setup.exe` / `unins000.exe`

## Invariants / assumptions
- Никакой логики состояния и ни одного текста о состоянии в C#: всё из `weto_core::presentation`,
  `weto_update::strings` и моделей моста.
- Строку моста освобождает только `weto_free_string`; `weto_stop` вызывается ровно раз.
- Без явного резолвера охраны нет: `GuardController::with_target_resolution(…, WindowsTargetResolver)`.
- `weto_core::path_text` понимает `/` и `\`, `C:\…`, `\\server`. `same_path` на Windows сравнивает без
  регистра (и вне ASCII) и по записи: `/` = `\`, повторы разделителей и `.` не значат ничего, `..`
  снимает сегмент. npm-шим передаёт node `npm\\node_modules\…` (`%~dp0` кончается разделителем),
  и цель `claude` из npm иначе не совпадала. Живой тест — `an_npm_shim_target_matches_its_running_node_script`.
- Обновление пускает только `https://github.com/squaretus/weto/releases/download/…` с суффиксом
  своей архитектуры; запрос и фрагмент в адресе отвергает общий `is_trusted_url`. Без верной подписи
  релиза (`SHA256SUMS.sig`), ассета с точным именем по версии и совпавшей суммы установщик не запускается.
- Имя ассета `weto-<v>-<arch>-windows-setup.exe` — контракт `weto.iss` (`OutputBaseFilename`),
  `build.sh`, `release.yml` и `asset_suffix`; меняется во всех четырёх.
- Режимы деинсталлятора не стартуют охрану и трей; `--uninstall` держит мьютекс экземпляра
  до своего выхода, чтобы второй Weto не поднялся посреди проверки и вопроса.

## Failure hotspots
- Цель, запущенная от администратора, на паузу не встаёт: процессу обычного уровня целостности
  права приостановки на неё не дают. Отказ виден в попапе (`permissionFailure`), обхода нет —
  Weto ставится и работает без прав администратора.
- Тихое удаление (`/VERYSILENT /SUPPRESSMSGBOXES`) при стоящих процессах всё равно покажет диалог
  самого Weto «Удалить всё равно» и будет ждать ответа: это обязательство вернуть стоящие,
  `/SUPPRESSMSGBOXES` гасит только вопросы Inno.
- Ручной запуск нового `setup.exe` поверх работающего Weto во время паузы закрывает его через
  `--quit`, и цели продолжаются — как при «Выход» из трея. Ждать конца паузы умеет только
  обновление из приложения: ручная установка — явное действие пользователя.
- Раскладка `SystemProcessInformation` — своя копия phnt; ошибка смещения ломает родителя и «стоит»,
  а не сборку. Ловит только `tests/live.rs`.
- Новые коды отказа `OpenProcess` для вышедших процессов — учёт досылал бы Resume мёртвому.
- Цель, замороженная навсегда при работающем weto и пустом учёте, — слои приостановки:
  кто-то снова зовёт `NtSuspendProcess` уже приостановленному процессу мимо памяти `held`
  (память у экземпляра — второй сигнальщик или другой путь стопа её не видит). Остаток: поток,
  родившийся во время паузы, работает до следующего прохода (≤250 мс).
- Голое имя цели, не совпавшее ни с чем, — молчаливо неохраняемая цель: «Небезопасно» в попапе,
  а журнал завершений пуст, потому что `terminate` нечего завершать.
  [bugs/bare-name-target-on-windows-matched-nothing](../bugs/bare-name-target-on-windows-matched-nothing.md).
  Обратная цена имени программы: `Claude` накрывает каждый `claude.exe` на машине, откуда бы
  он ни был запущен.
- `.bat`, набранный в уже открытом `cmd`, процесса не имеет и не охраняется (охраняются запущенные им программы).
- Окно размером «с заголовком» у окна без заголовка — лечится только `FitToPanel`, не `ResizeClient`.
- Restart Manager (`CloseApplications`) приложение в трее закрыть не умеет: установка поверх
  работающего без `--quit` в `PrepareToInstall` возвращала код 5. Не вышел за 20 с —
  установщик останавливается с просьбой закрыть Weto из трея, а не убивает его.
- Код 5 в тихой установке — файл занят: Inno повторяет замену 4 раза по секунде и под
  `/SUPPRESSMSGBOXES` выбирает «Прервать», а `DeinitializeSetup` поднимает прежнюю версию —
  снаружи это бесконечно предлагаемое обновление. Ждать надо процесс, а не мьютекс;
  [bugs/windows-update-offered-again-and-again](../bugs/windows-update-offered-again-and-again.md).
- Просьба выйти (`--quit`, `--uninstall`) повторяется раз в 250 мс, пока мьютекс занят:
  экземпляр берёт мьютекс сразу, а событие выхода заводит после `WetoBridge.Start()`. Одна
  просьба в этот промежуток не находила события и терялась — удаление сразу после
  переустановки отменялось на CI то на x86_64, то на arm64. Слушателя заводить раньше мьютекса
  нельзя: второй экземпляр перехватил бы просьбу, адресованную первому (событие auto-reset).

## Testing
- Чистая часть (`process_table`, `target_resolver`, `view`, `command`, `update`, `uninstall`) идёт
  и в Linux-контейнере; вызовы API — под `cfg(windows)`.
- `weto-sys-windows/tests/live.rs` и `weto-ffi/tests/abi.rs` — только на раннерах (настоящие процессы,
  Credential Manager, ключ `Run`, весь мост через ABI во временных `APPDATA`/`LOCALAPPDATA`).
- Приложение и установщик живой машины не имеют: CI снимает скриншоты окон и гоняет контракт
  установщика. Job-ы, флаги и ловушки PowerShell — `runbooks/tests.md`, раздел 4d; релиз — `runbooks/release.md`.

## Not here yet
Терминальная версия под Windows; подписи у `setup.exe` и `Weto.exe` нет.

## Related docs
- modules/linux-guard.md (разделы "Shared with Windows", "Self-update")
- runbooks/tests.md (разделы 4b, 4c, 4d), runbooks/release.md
- bugs/bare-name-target-on-windows-matched-nothing.md
- bugs/windows-target-frozen-by-stacked-suspensions.md
- bugs/windows-update-offered-again-and-again.md

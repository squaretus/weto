# Address services

## Goal
The guard used to ask ipinfo and a confirmation service on every 5 s probe, from a fixed set of
hosts. Now every 5 s it asks only for the external IPv4, from a list the user can edit (default:
the built-in `geojs`, `https://get.geojs.io/v1/ip.json`, field `ip`), and asks ipinfo and the country
confirmation only for a new address, an incomplete reading or when the services did not agree. A
disagreement pauses the targets (`ipServicesDisagree`). The rule and the reasons are in
[decisions/ip-address-services](../decisions/ip-address-services.md).

## Scope
- Core: `macos/Sources/WetoCore/AddressCheck.swift`, `IPService.swift`, `GuardMachine.swift`,
  `GuardPolicy.swift`, `Model/CheckEvent.swift`, `Model/JournalExport.swift`;
  `linux/crates/weto-core/src/ip_service.rs`, `guard_machine.rs`, `policy.rs`, `presentation.rs`.
- Guard and boundaries: `WetoSystem/IPChecker.swift`, `WetoShared/GuardController.swift`,
  `SettingsStore.swift`; `weto-sys/src/ip_check.rs`, `header_secrets.rs`, `weto-guard/src/controller.rs`,
  `runtime.rs`; Windows `weto-ffi/src/ip_services.rs`, `app.rs`, `command.rs`.
- UI: «Сервисы адреса» card right after «Сеть и гео» on all three platforms
  (`IPServicesCard.swift`, `weto-app/src/ip_services_card.rs`, `SettingsWindow.IpServices.cs`),
  the popup lines (who named the address), new design components (`docs/design-system.md`).
- Terminal version: `weto ipservice list|add|test|on|off|remove`, `status.json` fields.
- Shared: `shared/fixtures/guard-transitions.json` v5, `journal-export.json` v8 (schemaVersion 5).

## Changes
- Added: address check and the agreement rule; configurable services with plain and secret
  headers; the add-time test against the current verified exit; trigger `addressChanged`;
  `settings.ipServices` in the export (secret values `••••`); the secret record
  (`ip-service-secrets` in the Keychain / a 0600 file / Credential Manager `com.weto.ip-service-secrets`).
- Modified: the 5 s schedule no longer reaches ipinfo; a pause begun as «Адрес сменился» changes its
  reason to the disagreement without restarting the countdown; the popup readout; one check-log
  record per attempt (the address traces first).
- Removed: the "ipinfo on every probe" cadence.

## Risks
- A service the provider releases through another exit pauses the targets on a healthy VPN: the
  add-time test is a snapshot, the provider's choice drifts (`runbooks/verify-geo-services.md`).
- Secret values must never reach settings, journals, the export or argv: the store keeps a record
  apart, traces carry no headers, `weto ipservice add` reads them from stdin.
- A 3xx must stay a refusal: following it would carry a secret header to a foreign host.
- An unreadable secret record must not be overwritten.

## How to test
- [ ] One service: stop answering (block the host) — the targets pause only after the verdict is
  lost; a fresh address pauses at once with «Адрес сменился» and the full probe follows.
- [ ] Two services naming different addresses → pause «Сервисы адреса разошлись: a — A; b — B»;
  they agree again → the targets resume.
- [ ] Add a service with a secret header: it works, the export shows `••••`, the Keychain / file /
  credential record has the value, `config.toml` / the defaults do not.
- [ ] Add a service that answers IPv6 or a foreign exit → «Сохранить» stays disabled, the verdict
  says why.
- [ ] `weto ipservice off geojs` as the last active service is refused; `remove geojs` is refused.
- [ ] Automatic: `swift test`, `linux/scripts/dev.sh … cargo test --workspace`,
  `cd windows/crates && cargo test`, the fixtures on both sides.

## Related modules
- modules/weto-core.md, modules/weto-system.md, modules/weto-shared.md, modules/weto-menubar.md,
  modules/weto-design.md, modules/weto-cli.md, modules/linux-guard.md, modules/windows.md

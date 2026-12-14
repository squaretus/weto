# Address services: the guard asks only for the address, every 5 s, from a configurable list

## Problem

Every 5 s probe used to ask ipinfo for the address and the country, and a confirmation service
for the country again. The address is cheap and the country is expensive: the country of an
unchanged address does not change, yet the whole chain ran on the tick, and the confirmation
quota is shared with every client behind the same VPN exit
([geo-confirmation-services](geo-confirmation-services.md)). The set of sources was also fixed
in code, while the provider chooses the egress per destination: a host measured on one machine
may be released as another exit on the next one, and the user had no way to swap it.

## Decision

- **Two stages.** The *address check* runs every 5 s: all active address services, in parallel,
  one request each, only the external IPv4. The *full probe* (ipinfo plus the country
  confirmation) runs only when the address is new, when the remembered reading is incomplete
  (no confirmed country), or when the services did not give an agreement (then ipinfo is the
  address source). Only the last verified reading is remembered (`established`).
- **Configurable list.** A service is a name, an https URL, an optional JSON field path
  (`data.ip`; empty — the whole body is the address), plain and secret headers. The built-in
  `geojs` (`https://get.geojs.io/v1/ip.json`, field `ip`) cannot be deleted; at least one service
  is always active (switching off the last one is refused, removing the active ones re-enables
  the built-in). Only IPv4: an IPv6 answer is a refusal with a text that says what to look for.
- **Agreement over N active services** (`AddressCheck.agreement` / `weto_core::ip_service`):

  | N | agreed | disagreed | not enough |
  |---|---|---|---|
  | 1 | it answered | — | it was silent |
  | 2 | both, same address | both, different | one was silent |
  | 3+ | at least two the same, none different | answered ones differ | fewer than two answered |

  Silence is never a disagreement.
- **Disagreement pauses.** Reason `ipServicesDisagree(groups)` («Сервисы адреса разошлись:
  geojs, myip — A; ipinfo — B»). The same pause covers the case where the services agreed on A
  and the full probe (ipinfo) named B ≠ A: ipinfo is then its own group named `ipinfo`, and the
  reading B is **not** remembered. The owner's decision. A pause that began as «Адрес сменился»
  has its reason replaced by the disagreement, the countdown is not restarted; other reasons are
  not replaced by it (fixture `guard-transitions.json` v5, the replacement and its boundary).
- **Not enough answers → ipinfo is the source.** Same address as the remembered complete reading
  → `.degraded` («Помехи», targets keep running); ipinfo silent too → pause. A new agreed
  address pauses at once («Адрес сменился», country not checked) and starts the full probe with
  the check trigger `addressChanged`.
- **Repeat by schedule.** After a disagreement, a new address or silence the path is marked as
  answered (`answeredPath`, keyed by settings revision and fingerprint), so the tick does not
  declare the verdict lost again: the check repeats every 5 s, not every second.
- **Transport.** https only (a secret header must not travel in clear) and no redirects: a 3xx is
  the service's refusal, so a secret header never follows `Location` to a foreign host. One
  session per request, no connection pool, as in the full probe.
- **Secret header values live apart from the settings.** One record per install,
  `{"<service id>": {"<header>": "<value>"}}`: Keychain item `com.weto.ipinfo` / account
  `ip-service-secrets` on macOS, the 0600 file `ip-service-secrets` next to `token` on Linux and
  in the terminal version, Credential Manager `com.weto.ip-service-secrets` on Windows. The
  settings keep the header name only. An unreadable record is read as empty for the guard and is
  never overwritten by a write (it would erase values the user could still recover).
- **The journals are complete.** The URL is written whole (so a key does not belong in it —
  the card says so), the traces carry code, time and raw body, headers never. One check-log
  record per attempt: when a full probe follows the address check the record is the probe's and
  the address traces stand first in it. The export masks only secret values (`••••`):
  `settings.ipServices`, schemaVersion 5, fixture `journal-export.json` v8 with
  `ipServiceKeys` and `ipServiceHeaderKeys`.
- **Adding a service is tested against the current verified exit**, without ipinfo: the check
  asks the service and compares with the address of the remembered reading
  (`IPServiceVerdict`: matches the exit / nothing to compare with — both can be saved;
  differs, IPv6, no field, not an address, HTTP error, no answer — cannot). «Сохранить» is
  enabled only after an acceptable check. Commands: `weto ipservice list|add|test|on|off|remove`.

## Reasoning

- The country is a property of the address, so asking for it again while the address is the same
  spends the shared quota for nothing; the address is the only thing that has to be re-read often.
- Equal services and a counting rule instead of a primary with a fallback: a single flaky or
  foreign-exit service must not decide alone, and a service that merely did not answer must not
  look like a leak. Disagreement is positive information that the exit is unknown, hence a pause
  and not a kill.
- The add-time test exists because of the measured provider behaviour: a destination released as
  another exit names a foreign address on a perfectly healthy tunnel, and an address service of
  that kind would pause the targets every time. Catching it when the service is added is cheaper
  than catching it on the tick.

## Consequences

- ipinfo is no longer asked every probe; its country is as old as the last full probe, and an
  address change is caught by the next address check (≤ 5 s) instead of by ipinfo.
- A configured service the provider later starts releasing through another exit pauses the targets
  with `ipServicesDisagree` until it is switched off. The add-time test is a snapshot; the provider's
  choice drifts ([runbooks/verify-geo-services](../runbooks/verify-geo-services.md)).
- Editing the list neither bumps the settings revision nor voids the verdict (as with the pause
  ceiling): the next check goes by the new list.
- Check-log trigger `addressChanged` is new; the popup shows who named the address and, on a
  disagreement, one line per address.
- Pause reasons (`UnprovenReason`) after this decision: `exitNotVerified`, `addressChanged`,
  `geoUnavailable`, `confirmationUnavailable`, `ipServicesDisagree`.

Implementation: macOS `WetoCore/AddressCheck.swift`, `IPService.swift`, `WetoSystem/IPChecker.swift`,
`WetoShared/GuardController.swift` (`performCheck`), `SettingsStore.swift`; Linux
`weto-core/src/ip_service.rs`, `weto-sys/src/ip_check.rs`, `weto-sys/src/header_secrets.rs`,
`weto-guard/src/controller.rs`; Windows `weto-ffi/src/ip_services.rs`.
Flow: [overview](../overview.md).

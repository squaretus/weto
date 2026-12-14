# UpdateKit (portable update mechanism)

## Purpose
The whole update mechanism — hourly check, decision to show, the dialog, deferral, and the
root install with live progress — packaged as a separate SPM package under `macos/Packages/UpdateKit`
so it can be moved to another project by copying the folder. The package knows no constant of
any concrete application: repository, mach service name, install paths, defaults suite and
intervals all arrive in `UpdateFeedConfiguration`. weto's glue is three places:
`macos/Sources/WetoCore/WetoUpdate.swift` (the configuration value),
`macos/Sources/WetoShared/WetoUpdateTheme.swift` (colors, fonts, button builders) and
`macos/Sources/WetoHelper/main.swift` (the daemon entry point).

Six targets, split along linking boundaries: the root daemon links Core + XPC + Signature +
Helper and never pulls SwiftUI; the app links Core + XPC + UpdateKit + UpdateKitUI and never pulls
the root logic; the terminal version (`WetoCLI`) takes Core + Signature only. `UpdateKitSignature`
is the one target with `CryptoKit` (Ed25519 over `SHA256SUMS`); the rest of the package imports no
cryptography — `module-boundary-contract.sh` checks the import list of each target.
Why the signature and the pinned client exist at all:
[decisions/release-signing-without-team-id](../decisions/release-signing-without-team-id.md).

## Key files
- `macos/Packages/UpdateKit/Package.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/UpdateFeedConfiguration.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/UpdatePolicy.swift`, `UpdateDeferral.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/UpdateProgress.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/UpdateDialogModel.swift`, `UpdateStrings.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/SemanticVersion.swift` (versions, `UpdateInfo`, `ReleaseParser`)
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/ReleasePackageURL.swift` (first address: only
  `https://github.com/<owner>/<repo>/releases/download/…`, redirects only to the delivery hosts)
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/ReleaseChecksums.swift` (`ChecksumList` — exact-name lookup in
  `SHA256SUMS`; `ReleaseSignatureAssets`; `ReleaseVerificationFailure` with the shared texts)
- `macos/Packages/UpdateKit/Sources/UpdateKitSignature/ReleaseVerifier.swift` (`expectedSHA256(forAsset:sums:signature:)`,
  `verifyFile`, chunked `sha256Hex`)
- `macos/Packages/UpdateKit/Sources/UpdateKitXPC/UpdaterHelperProtocol.swift`, `UpdaterXPCClient.swift`, `UpdaterService.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKit/UpdateController.swift`, `UpdateBoundaries.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKit/UserDefaultsUpdateStore.swift`, `URLSessionReleaseFetcher.swift`, `HelperUpdateInstaller.swift`,
  `UninstallAuthorization.swift` (administrator password for the right `uninstallRightName`:
  `AuthorizationRef` + external form, failures with user texts)
- `macos/Packages/UpdateKit/Sources/UpdateKitUI/UpdateTheme.swift`, `UpdateDialogView.swift`, `UpdateWindowPresenter.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitHelper/UpdaterHelperService.swift`, `HelperUpdateFlow.swift`, `HelperInstallState.swift`, `PackageDownloader.swift`, `ReleaseChecker.swift`, `ClientAuthorization.swift`
- `macos/Packages/UpdateKit/Sources/UpdateKitHelper/ClientPin.swift` (pinned cdhash file), `TrustedPath.swift` (`lstat` checks of
  directories/files owned by root), `ReleaseAssetFetcher.swift` (`SHA256SUMS` and `.sig` into memory, 1 MB cap),
  `UninstallAuthorizer.swift` (`UninstallAuthorizing` boundary, `AuthorizationCopyRights` without interaction),
  `HelperLogger.swift` (unified log plus the rotated file)
- `macos/Packages/UpdateKit/Tests/…` — run with `swift test --package-path macos/Packages/UpdateKit`

## Entry points
- `UpdateController.start()` — one immediate check plus the hourly loop; starting twice does
  not create a second loop.
- `UpdateController.checkNow()` — manual check; ignores skip and reminder and always shows
  the dialog. The only way back to a skipped version.
- `UpdateController.install()` / `skipCurrentVersion()` / `remindLater(_:)` / `dismissDialog()`
  — dismiss equals "remind in 3 hours"; silently closing a window must not mean "never again".
- `UpdateController.isAutoInstallEnabled` — the same setting behind the dialog checkbox and
  the settings toggle; turning it on with an update pending starts the install immediately.
- `UpdateController.availableUpdate` / `bannerUpdate` / `dialogModel` / `progress` — what UI reads.
  `bannerUpdate` is `nil` while the policy verdict is `silent`, so a skipped or deferred version
  hides the banner too.
- `UpdatePolicy.decide(latest:deferral:now:) → .silent | .prompt | .install` — the only place
  that decides. Pure function, tested synchronously.
- `UpdaterHelperService(configuration:)` — daemon side: `NSXPCListenerDelegate` plus the three
  protocol methods. `shouldAcceptNewConnection` asks `ClientAuthorization.decide()`:
  `.requirement("cdhash H\"…\"")` → `connection.setCodeSigningRequirement`, `.refused(text)` → the
  connection is dropped with the reason in the log, `.legacyPath` — DEBUG builds only.
- `UpdaterHelperProtocol.uninstallHelper(authorization: Data, reply:)` — `AuthorizationExternalForm` of a
  reference whose right was obtained interactively by the client; no right — nothing is removed.
- `ReleaseVerifier(publicKeyBase64:).expectedSHA256(forAsset:sums:signature:)` — the shared algorithm:
  valid signature over the exact bytes of `SHA256SUMS` → the line with exactly this asset name.
  `UpdateFeedConfiguration.assetName(forVersion:)` builds that name from the tag's version.

## Boundaries (the only things tests substitute)
`ReleaseFetching`, `UpdateInstalling`, `UpdateStateStoring`, `UpdateClock`, `URLOpening`.
`SystemURLOpener` lives in weto, not in the package: `UpdateKit` must not link AppKit.

## Gotchas
- **`UpdateKitCore` imports no system frameworks and performs no I/O** — same invariant as
  `WetoCore`, same reason: the bulk of the tests stays synchronous and mock-free.
- **`UpdateKitXPC` has no dependencies at all.** The XPC boundary carries numbers and strings;
  mapping the `(Int, Double, String?)` triple into `UpdateProgress` is Core's job.
- **An unknown phase code reads as `.installing`, never as `.idle`.** An older daemon that
  predates `installState` must not look like a finished install.
- **Silence from the daemon is neither success nor failure** — the controller keeps the
  progress up instead of pretending the install ended.
- **The reminder is stored as an absolute date** and capped at six hours ahead: moving the
  system clock backwards would otherwise lock updates away for an arbitrary time.
- **Auto-install runs with no dialog** and relies on the app's launch agent having
  `KeepAlive`: the installer terminates the app and launchd brings it back.
- **The install fraction is only meaningful while downloading.** `installer` reports no
  progress, so the installing phase is honestly indeterminate.
- **The action row splits the free width evenly — one spacer per gap.** Buttons are
  `fixedSize`, and with a single spacer the row read as two groups: «Пропустить версию» pinned
  left, «Напомнить позже» and «Обновить» stuck together on the right (50 pt of air against 16).
  Two spacers give one measured gap each. The row also lives outside the text column, or
  the labels would be truncated to «Проп…».
- **`theme.width` is a promise the package cannot keep on its own.** Because the buttons are
  `fixedSize`, a window narrower than the row clips the last button instead of shrinking a
  label — «Обновить» ran off the right edge at 480 pt while the row needed 507. The host theme
  must check its own number against `UpdateDialogView.minimumWidth(fittingButtons:)` with the
  live controls measured; weto does it in `WetoUpdateThemeTests`. The package exposes the
  arithmetic and its layout constants (`padding`, `rowSpacing`) so the check cannot drift from
  the view.
- **The daemon never receives a URL or a version from the client** — it re-checks the release
  itself. Otherwise any authorized process could ask root to install an arbitrary package.
- **The order in `HelperUpdateFlow` is a contract:** release check → `SHA256SUMS` + `.sig` fetched
  and verified → reply `nil` to the client → download → sum of the file → `installer`. A failure
  before the reply is returned to the client (`refuse`), after it is recorded (`fail`) — and the
  unverified file is deleted. The asset name comes from the version, never from the response.
- **The client is a cdhash, not a path.** `ClientPin` reads `/var/db/weto/client-cdhash` through
  `TrustedPath` (directory root 0700 and the file root 0600, not links) and refuses anything but 40
  lowercase hex characters, because the string goes into the code-requirement language. Missing
  pin — no connections (the release build has no path fallback). The helper also re-pins after its
  own successful install, as a safety net when `postinstall` did not run.
- **Every new piece of configuration is a field of `UpdateFeedConfiguration`**, not a constant
  here: `assetNameTemplate` (`Weto-{version}.pkg` on arm64, `Weto-Intel-{version}.pkg` on Intel — `WetoUpdate.assetNameTemplate(for:)`, chosen by the build's architecture; the package knows neither), `releaseSigningPublicKey`, `clientPinPath`,
  `uninstallRightName`, `logFilePath`; weto's values sit in `WetoUpdate.swift`, and a test pins the
  key to `shared/release/signing-public-key.txt`. `packagePath` is `<workingDirectory>/update.pkg`.
- **`UpdateInfo.checksumsURL` / `signatureURL` are `""` for a missing asset** — an unsigned
  release is detected by the daemon, not hidden by the app. `ReleasePackageURL.isTrusted` needs
  `owner` and `repository` now: the first address must be this repository's `releases/download/…`.

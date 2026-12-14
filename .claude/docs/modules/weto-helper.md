# WetoHelper (privileged update daemon)

## Purpose
The only root code in the project. `installer -pkg` requires root, so installing an update
cannot happen inside the sandboxed menu bar app. `com.weto.helper` runs as a system
LaunchDaemon, queries the GitHub release itself, checks the release signature, downloads the
`.pkg` into a root-owned directory and installs it. The XPC surface is deliberately parameterless
*and* narrow: the client may only say "install an update" (never *which* one), ask how the last
attempt ended, or ask the daemon to remove itself — and only the app that is pinned by cdhash may
talk to it at all. Why this shape: [decisions/release-signing-without-team-id](../decisions/release-signing-without-team-id.md).

## Key files
- `macos/Sources/WetoHelper/main.swift` — the whole target: builds `UpdaterHelperService` from
  `WetoUpdate.configuration` and resumes the listener. All logic lives in `UpdateKitHelper`.
- The LaunchDaemon plist `/Library/LaunchDaemons/com.weto.helper.plist` is **not a file of the
  repository and not in the package payload**: `macos/scripts/postinstall` writes it (only when
  the content changed) with `RunAtLoad`, `KeepAlive`, the mach service and
  `AbandonProcessGroup`. `launch-agent-contract.sh` fails if the payload carries one.
- `macos/scripts/preinstall`, `macos/scripts/postinstall` (pin, right, daemon restart)
- `macos/Packages/UpdateKit/Sources/UpdateKitHelper/` — service, install flow, downloader,
  `ClientAuthorization` + `ClientPin`, `TrustedPath`, `ReleaseAssetFetcher`, `UninstallAuthorizer`,
  `HelperLogger`
- `macos/Packages/UpdateKit/Sources/UpdateKitCore/ReleasePackageURL.swift` (URL rules),
  `ReleaseChecksums.swift`; `UpdateKitSignature/ReleaseVerifier.swift` (Ed25519)
- `macos/Packages/UpdateKit/Sources/UpdateKitXPC/` (protocol and client side)

## Entry points
Mach service `com.weto.helper` (`NSXPCListener`, `MachServices` in the LaunchDaemon plist).
Protocol `UpdaterHelperProtocol` — three methods, each with a real caller in the app:
- `performUpdate(reply: (String?) -> Void)` — replies `nil` **before** download/install finish;
  the reply means "accepted", not "installed". Refuses early with a message when a second
  install is running, when the installed app's version cannot be read, when the release is not
  newer, when the release has no package of the exact name, or when the signature check fails
  («Обновление не прошло проверку подписи: …»).
- `installState(reply: (Int, Double, String?) -> Void)` — phase code, downloaded fraction and
  the failure text. Read-only, which is what justifies it on a root surface. Polled by
  `UpdateController` every 0.4 s while an install is in flight.
- `uninstallHelper(authorization: Data, reply: (String?) -> Void)` — self-removal, only with the
  administrator password: `authorization` is the `AuthorizationExternalForm` of a reference whose
  right `com.weto.helper.uninstall` the *client* obtained interactively; the daemon checks it
  with `AuthorizationCopyRights` without interaction. No right → «Удаление отклонено: нет
  подтверждения администратора», nothing is removed. Then `launchctl bootout` of itself.

There is no version handshake and no release check over XPC: those methods were removed
because they had no callers while being executed as root. Checking is `UpdateController`'s job,
over plain HTTP. Callers: `UpdateKit/HelperUpdateInstaller.swift` (install + progress poll),
`WetoShared/Maintenance.swift` (`authorizeUninstall()` before the first removal step, then
`uninstall(authorization:)`; `UpdateKit/UninstallAuthorization.swift` asks for the password).

## Dependencies
- launchd (system domain): `/Library/LaunchDaemons/com.weto.helper.plist`, `RunAtLoad` + `KeepAlive`.
- Binary location: `/Library/PrivilegedHelperTools/com.weto.helper` (root:wheel, 0755).
- External API: `https://api.github.com/repos/<owner>/<repo>/releases/latest` (30 s timeout);
  assets `Weto-<version>.pkg` (arm64) or `Weto-Intel-<version>.pkg` (Intel build), `SHA256SUMS`, `SHA256SUMS.sig` of the same release.
- URLs: the first address only `https://github.com/<owner>/<repo>/releases/download/…`
  (`ReleasePackageURL.isTrusted`); redirects only to `github.com`, `objects.githubusercontent.com`,
  `release-assets.githubusercontent.com`.
- Binaries invoked: `/usr/sbin/installer`, `/bin/launchctl`, `/usr/bin/security` (removes the right on uninstall).
- Reads `/Applications/Weto.app/Contents/Info.plist` (`CFBundleShortVersionString`) and the
  signing information of `/Applications/Weto.app` (`SecStaticCode`, for the pin).
- Reads/writes `/var/db/weto/client-cdhash`.
- Libraries: `UpdateKitCore`, `UpdateKitSignature` (`CryptoKit`), `UpdateKitXPC`,
  `UpdateKitHelper`, `WetoCore` (configuration value), `libproc`, `Security`.
- DB / queue: none.

## Side effects
- Filesystem: `/var/db/weto` and `/var/db/weto/updates` (0700, root, `lstat`-checked), writes
  `update.pkg` (0600), deletes the package after `installer` regardless of exit status, and
  immediately when its sum does not match. Writes `/var/db/weto/client-cdhash` (temp file
  `O_EXCL|O_NOFOLLOW` + `rename`) after its own successful install.
- Log: unified log (subsystem `com.weto.helper`, category `Helper`, `privacy: .public`) **and**
  `/Library/Logs/weto-helper.log` (root, 0644, rotates at 1 MB to `.1`, `O_NOFOLLOW`; after the
  open it checks a regular file with one link and its own owner — a hard link would pass
  `O_NOFOLLOW`). Writing never throws: no directory or space just drops the line.
- Runs `installer -pkg <path> -target /` — replaces `/Applications/Weto.app` and its own binary.
- `uninstallHelper` removes `/Library/LaunchDaemons/com.weto.helper.plist`,
  `/Library/PrivilegedHelperTools/com.weto.helper`, `/var/db/weto/updates` and the authorization
  right, then `launchctl bootout system/com.weto.helper` after a 0.3 s delay (bootout kills the
  process, so it must happen after the XPC reply).
- In-memory `HelperInstallState` (phase + fraction + failure) under an `NSLock`; never
  persisted. `begin()` resets it, so a stale failure cannot leak into a new attempt, and it is
  lost entirely when the daemon restarts. Nothing else is cached — the daemon keeps no `UpdateInfo`.

## Invariants / assumptions
- **`performUpdate` takes no parameters.** The daemon re-runs its own release check and uses
  only its own URLs. Accepting a URL or version from the client would mean any
  authorized process could ask root to install an arbitrary package.
- **Nothing is installed without a verified signature.** Order in `HelperUpdateFlow`: release check →
  `SHA256SUMS` + `SHA256SUMS.sig` (`ReleaseAssetFetcher`, 1 MB cap) → Ed25519 verification with
  `UpdateFeedConfiguration.releaseSigningPublicKey` → the sum of the asset named
  `assetName(forVersion:)` (built from the tag, **not** taken from the response) → reply `nil` →
  download → sum of the file → `installer`. A key that is not 32 raw Ed25519 bytes passes nothing.
- **Version compared is the installed app's**, read from `/Applications/Weto.app/Contents/Info.plist`,
  not the daemon's own build. `installedAppVersion` is `String?` and a missing, unparseable or
  empty `CFBundleShortVersionString` **stops the install** with "Не удалось прочитать версию
  установленного приложения". It must not degrade to `"0.0.0"`: that made every release look
  newer, i.e. root installed a package on no basis at all.
- **A failure after the `nil` reply must be recorded, not just logged.** `fail(_:)` →
  `HelperInstallState.finish(failure:)` is the only way the user can learn that the download, the
  sum or `installer` failed — the XPC reply is long gone. Any new terminal branch after the reply
  needs the same call; before the reply, `refuse(_:)` answers the client directly.
- **The package never passes through `/tmp`.** A world-writable staging path allows swapping
  the file between download and `installer`. `/var/db/weto` and `updates` must be a real
  directory (not a link), owned by root, mode ≤ 0700 (`TrustedPath`, `lstat`); otherwise the
  download is refused with the reason in the log, and an existing directory with wide rights is
  not silently fixed.
- **Authorization is by the pinned cdhash, not by path.** `ClientAuthorization.decide()` reads
  `/var/db/weto/client-cdhash` (written by `postinstall` and by the daemon after an install),
  checks the directory (root 0700) and the file (root 0600, not a link, 40 lowercase hex) and
  hands the system the requirement `cdhash H"<hash>"`; the check is
  `NSXPCConnection.setCodeSigningRequirement`, i.e. by the connection's audit token — path swaps
  and pid reuse do not apply. No file or an untrusted one → the connection is refused with a log
  line. Only the DEBUG build of the daemon falls back to the old path check
  (`/.build/…` suffixes); it does not exist in the release package. The app is signed with
  hardened runtime (`build.sh` fails without it), otherwise `DYLD_INSERT_LIBRARIES` would inject
  code into the pinned binary. **Not a defence against root**: root can rewrite the pin and the
  binary — accepted, as before.
- **Self-removal needs the password.** Without `com.weto.helper.uninstall` (rule
  `authenticate-admin`, registered by `postinstall`) any process that got through the pin could
  delete the only updater.
- **`postinstall` leaves the daemon loaded.** `preinstall` does not unload it (`installer` is its
  child); `postinstall` restarts it last (up to three `bootstrap` attempts, one second apart),
  and a `trap … EXIT` bootstraps it if the script fell earlier. The plist has
  `AbandonProcessGroup`, or launchd would kill the installer together with the restarted daemon.
- `delegate` and `listener` in `main.swift` are global `let`s on purpose: `NSXPCListener.delegate`
  is weak, and a release build would free the delegate right after `resume()`.
- `isInstalling` allows one install at a time; it is reset in every terminal branch
  (`finishInstalling`) — including the failure paths of download and install.

## Failure hotspots
- **The install still kills the app, and may restart the daemon.** `preinstall` does
  `killall WetoMenuBar`, so the app showing the progress dies mid-flight; that is the expected
  outcome, not an error (`UpdaterXPCClient` re-creates the connection after invalidation).
  The daemon is restarted by `postinstall`, which is why `AbandonProcessGroup` matters.
- **Install failure survives only in memory** (and in the log file). `fail` logs *and* records into
  `lastFailure`; the app has to ask for it within the daemon's lifetime. A `KeepAlive` respawn,
  `bootout`, or a client that quits before the next poll all mean the message is never seen;
  `/Library/Logs/weto-helper.log` (or `log show --predicate 'subsystem == "com.weto.helper"'`)
  still has it.
- **No pin file → no connections at all.** After a manual copy of the app, or with a failed
  `postinstall`, the app cannot update or uninstall the daemon through the UI. Look for
  `соединение отклонено: … закрепление приложения (cdhash) не найдено` in the log. The pin is
  rewritten on every package install, because every build has its own cdhash.
- **A hardened-runtime or ad-hoc re-sign changes the cdhash.** An app re-signed by hand (or built
  by `swift run`) is not the pinned one and is refused.
- Version drift after a manual/partial install: the daemon may keep running an old build while
  `/Applications/Weto.app` is new, since it compares against the app plist, not itself. With no
  version handshake left on the protocol, nothing detects that.
- `uninstallHelper` reports per-path failures as a joined string; a partial failure leaves the
  daemon loaded until the next boot.
- `postinstall` hard-fails if the helper binary is missing, if `codesign` gives no cdhash for the
  installed app, or if `launchctl bootstrap system` refuses after three attempts — deliberate, an
  unloadable or unpinned daemon means no auto-update at all. Failing to register the uninstall
  right is only a warning: the system then applies the default rule to an unknown right.

## Related docs
- `.claude/rules/ARCHITECTURE.md` — module index entry **WetoHelper**.
- `modules/update-kit.md` — the package, the shared protocol and its client.
- `decisions/release-signing-without-team-id.md` — the signature, the pin, the password.
- `decisions/ad-hoc-signing-and-its-two-prompts.md` — why the identity is unstable.
- `runbooks/release.md` — what a release must contain for this daemon to be able to install it,
  and the manual check of the helper.

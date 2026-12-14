# Release signing without a Team ID: our own Ed25519 key, and a pinned cdhash for the helper

## Problem

There is no Apple Developer ID and no Team ID ([ad-hoc-signing-and-its-two-prompts](ad-hoc-signing-and-its-two-prompts.md)),
so neither Apple's signature nor `SecCodeCheckValidity` with a team requirement can say that an
update or an XPC client is ours. Yet the macOS helper runs `installer` as root on a package it
downloaded, and every other update path (Linux app, Windows installer, the terminal version on
both platforms) replaces executable code from the same GitHub Release. Until now the only
integrity check was `SHA256SUMS` from that very release: it protects against a damaged file,
not against a replaced one — whoever can change an asset can change the sums beside it. The
helper also let in any process running from `/Applications/Weto.app/…` (a path, not an identity),
and anyone with an XPC connection could ask it to remove itself.

## Decision

- **Our own key is the trust anchor.** Ed25519 signature of the exact bytes of `SHA256SUMS`,
  published as the asset `SHA256SUMS.sig` (64 raw bytes). The private key is the GitHub Actions
  secret `WETO_RELEASE_SIGNING_KEY` (PEM, PKCS8); the `publish` job signs with
  `openssl pkeyutl -sign -rawin`, immediately verifies with the public key from the repository
  and only then publishes. No secret, or a failed verification — the job fails and **no unsigned
  release goes out**. The public key is `shared/release/signing-public-key.txt` (base64 of the raw
  32 bytes) and a constant in each platform's code; a test keeps every constant equal to the file.
  `shared/fixtures/release-signature.json` (test key; cases ok, assetMissing, badSignature) is run
  by Swift and Rust.
- **Every update path verifies it,** in one order: `SHA256SUMS` and `SHA256SUMS.sig` of the same
  release (same trusted hosts) → signature → the line whose name is *exactly* the asset's name →
  download the asset → its sha256 equals the line. The asset name is **built from the tag's
  version** (`Weto-<v>.pkg` / `Weto-Intel-<v>.pkg`, `weto-<v>-<arch>-linux.tar.zst`, `weto-cli-<v>-linux-<arch>.tar.gz`,
  `weto-cli-<v>-macos-<arm64|x86_64>.tar.gz`, `weto-<v>-<arch>-windows-setup.exe`), not taken from the
  response: otherwise an old, validly signed asset would pass for a new one. The archive of an
  unsigned release is not even downloaded. Any failure installs nothing, with the same text on
  every platform: «Обновление не прошло проверку подписи: <причина>» — `релиз не подписан`,
  `подпись не совпала`, `файла <имя> нет в списке контрольных сумм`,
  `контрольная сумма <имя> не совпала`. `shared/cli/install.sh` does not verify (it is
  downloaded from the release itself) and was deliberately left alone.
- **Helper: the client is pinned by cdhash, not by path.** `postinstall` writes the cdhash of the
  freshly installed app into `/var/db/weto/client-cdhash` (root, 0600, in a root 0700 directory),
  and the helper rewrites it after its own successful install. For every connection the helper
  reads the pin and calls `NSXPCConnection.setCodeSigningRequirement("cdhash H\"…\"")` — a check
  by the connection's audit token, immune to path swaps and pid reuse. No pin file — no
  connection (a DEBUG helper falls back to the old path check; the release package has no such
  code). The app is signed with hardened runtime (`codesign --options runtime`), otherwise
  `DYLD_INSERT_LIBRARIES` would inject code into the allowed binary and walk around the check.
- **Self-removal needs the administrator password.** `uninstallHelper(authorization:)` takes an
  `AuthorizationExternalForm`; the client obtains the right `com.weto.helper.uninstall` (rule
  `authenticate-admin`, registered by `postinstall`) interactively, the helper checks it without
  interaction. Refusal or cancel — nothing is removed, the app keeps running.
- **Install hygiene.** `postinstall` no longer writes as root into `$HOME` (the agent plist is
  written by the user's process through `launchctl asuser <uid> sudo -u <user>`, temp file +
  `mv`); `preinstall` does not unload the helper — `postinstall` restarts it at the very end and a
  `trap … EXIT` bootstraps it if the script failed earlier; the helper plist has
  `AbandonProcessGroup`, so `installer` (the helper's child) survives the restart. `/var/db/weto`
  and `updates` are `lstat`-checked (not a link, owner root, mode ≤ 0700). The helper log is also
  `/Library/Logs/weto-helper.log` (root, 0644, rotated at 1 MB, one previous file, opened with
  `O_NOFOLLOW` and checked for a single link).
- **Terminal version.** `sudo weto service install` (system service) refuses a binary, or any of
  its parent directories, that is not owned by root or is writable by group/others; the text is
  the same on macOS and Linux. macOS `weto update` writes its temp file with
  `unlink` + `O_CREAT|O_EXCL|O_NOFOLLOW`.

## Reasoning

- Signing `SHA256SUMS` rather than every asset keeps one signature for ~10 assets on three
  platforms, and the sums file was already the index every updater reads.
- Ed25519 needs nothing new: `CryptoKit` on macOS (confined to the `UpdateKitSignature` target so
  `UpdateKitCore` keeps no system frameworks), `ring` on Rust (already under rustls), `openssl` in CI.
- A cdhash is the one identity a code has without a Team ID. It changes on every build, which is
  why the pin is written on every install.

## Consequences

- **One key, no rotation path.** The public key is compiled into every installed copy; a lost or
  replaced key means installed copies stop accepting updates until reinstalled by hand. The owner
  keeps their own copy of the key. A leaked CI secret lets whoever holds it sign.
- **The first release with verification is installed by the old mechanism**: installed copies that
  predate it do not check signatures, and the pin file does not exist until a package with the new
  `postinstall` has run. See [runbooks/release](../runbooks/release.md).
- The pin does not protect against root: root can rewrite the file or the binary. Accepted, as
  before; a Developer ID would replace it with a team requirement.
- Ad-hoc signing means every update changes the cdhash; the Keychain prompt is unchanged, and the
  new secret record `ip-service-secrets` lives in the same Keychain service, so by the same
  mechanism it is expected to be asked about once per update too (not observed yet).
- A hardened-runtime build is checked in `build.sh` (`flags=…runtime`) and the real installation
  with a password can only be verified by hand: procedure in the runbook.

Implementation: `macos/Packages/UpdateKit/Sources/UpdateKitSignature/`, `UpdateKitHelper/`
(`ClientPin`, `ClientAuthorization`, `HelperUpdateFlow`, `TrustedPath`, `HelperLogger`,
`UninstallAuthorizer`), `macos/scripts/postinstall`, `preinstall`, `build.sh`;
`linux/crates/weto-update/src/signature.rs`; `windows/crates/weto-ffi/src/update.rs`;
`.github/workflows/release.yml` (`Sign checksums`). Modules: [update-kit](../modules/update-kit.md),
[weto-helper](../modules/weto-helper.md).

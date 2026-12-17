# Updates

How Serein finds, verifies and installs new versions. One TUF repository, run by us, is the source of
truth for every platform. Each platform keeps its own installer, and a second check that does not
depend on TUF stands behind it.

Status: design only. Nothing here is built yet. `update-check.serein.example` is a placeholder; we
do not have the domain.

## Where we are now

- Releases are ad-hoc-signed disk images on GitHub releases, with a `.sha256` next to them, built by
  hand with `Tools/release-binary.sh <tag>`. Users clear the quarantine flag with `xattr` by hand.
- MacPorts builds from source with `macports/aqua/serein/Portfile`, pinned to the release commit.
- Linux builds from source (`Tools/linux/build-desktop.sh`). There is no package yet.
- Windows is being ported (QtSwiftUI first).
- The app has no updater. `SettingsTab.swift` sets `isAutoDownloadUpdatesSupported = false`.
  `SignalUI/Components/DialogUpdate.swift` is ported with all of upstream's states but is not used,
  and its download links still point at signal.org.
- `Tools/make-installer.sh` already signs with a Developer ID (`SEREIN_SIGN_IDENTITY`) and notarises
  (`NOTARY_PROFILE`), but we have no Developer ID.

## What we protect against

TUF's threat list, applied to us:

| Attack | Example | What stops it |
|---|---|---|
| Arbitrary software | The update host or CDN serves a malicious build | Targets metadata signed offline; file length and SHA-256/384 checked before use |
| Rollback | An old, vulnerable build is offered as "the latest" | Metadata versions never go down; the version floor in the client (below) |
| Freeze | The host keeps serving old metadata so users never hear of a fix | Timestamp metadata expires in two days; the app says so |
| Mix and match | Metadata from different moments is combined | Snapshot pins every targets file; timestamp pins snapshot |
| Endless data | The host streams gigabytes | Fixed size limits on every metadata and target download |
| Key compromise (online key) | The CI key for timestamp/snapshot leaks | That key cannot sign targets; rotate it from root |
| Key compromise (root) | — | Root key stays offline on a YubiKey; a spare YubiKey allows rotation |

What it does not cover: a user who installs an old disk image by hand, and a compromised build
machine. Reproducible builds are a separate project.

## Channels

| Platform | Package | Delivered by | Second check, independent of TUF |
|---|---|---|---|
| macOS | dmg | TUF; installed by a small helper | Developer ID signature with our Team ID |
| Linux | Flatpak | Our OSTree repository; the commit is pinned by TUF | GPG signature on the repository; `/.flatpak-info` commit check |
| Windows | MSIX | TUF; installed with `PackageManager` | MSIX publisher signature (Windows checks it) |
| MacPorts | Portfile | `port upgrade` | Portfile checksums |
| Flathub (maybe later) | Flatpak | Flathub | Flathub's key |

The in-app updater runs only in builds made for a TUF channel. MacPorts and Flathub builds have it
compiled out or switched off: `release-binary.sh` writes `SereinUpdateChannel = dmg` into Info.plist,
the Flatpak manifest and the MSIX build set their own value, and a build without the key never
checks.

## The TUF repository

Tooling: [tuf-on-ci](https://github.com/theupdateframework/tuf-on-ci). The repository lives in a
separate GitHub repo. Signing happens in pull requests, and CI publishes the metadata. No server
software is needed: metadata and targets are static files. GitHub Pages or any CDN can serve them
under `update-check.serein.example`.

### Roles and keys

| Role | Key | Threshold | Expiry | Signed when |
|---|---|---|---|---|
| root | YubiKey A (PIV), spare YubiKey B listed as a second root key | 1 | 1 year | Key changes, yearly renewal |
| targets | YubiKey A | 1 | 3 months | Every release; renewal every quarter |
| snapshot | Online key in a cloud KMS | 1 | 1 week | By CI, after every targets change and on a schedule |
| timestamp | Same online key | 1 | 2 days | By CI, every day |

- One signature is enough everywhere: no threshold signing.
- YubiKey B is not a second signer. It is a spare that is valid on its own, kept offline somewhere
  else. Without it, losing YubiKey A means installed clients can never move to a new root.
- The online key can only sign snapshot and timestamp. If it leaks, the attacker can at most freeze
  users until we rotate it, not ship code.
- If CI stops running, timestamp expires within two days and every client shows the "cannot check
  for updates" notice. That is intended: silence must not look like "no updates".

### Algorithm: P-384

Plan: ECDSA P-384 with SHA-384 (`ecdsa-sha2-nistp384`) for every key.

- macOS: CryptoKit `P384.Signing`.
- Linux and Windows: swift-crypto `P384.Signing`. We already use swift-crypto 5.1.1 on Linux.
- YubiKey PIV supports P-384 keys.

To check before we commit to it: that tuf-on-ci's YubiKey signer and its KMS signer both accept
`ecdsa-sha2-nistp384`, and that the KMS we choose offers P-384. If either does not, fall back to
P-256 (`ecdsa-sha2-nistp256`); the client code is the same apart from the curve.

### Targets

One entry per build, with custom fields the client reads after the signature checks pass:

```json
"Serein-0.3.0-macos-arm64.dmg": {
  "length": 98765432,
  "hashes": { "sha256": "…", "sha384": "…" },
  "custom": { "version": "0.3.0", "platform": "macos", "arch": "arm64", "minOS": "27.0", "channel": "stable" }
},
"Serein-0.3.0-windows-x64.msix": { … "custom": { "platform": "windows", "arch": "x64", … } },
"flatpak/x86_64/stable": {
  "length": 0, "hashes": { "sha256": "<ostree commit checksum>" },
  "custom": { "version": "0.3.0", "platform": "linux", "arch": "x86_64", "ostreeRef": "app/<app-id>/x86_64/stable" }
}
```

For Flatpak the target is not a file to download. It names the OSTree commit, and that commit's
checksum covers every file in the build.

A beta channel can later be a delegated targets role, with its own key.

## The client

A new Swift package module (working name `UpdateCheck`). It is a parser of untrusted input, so it
follows the project rules: a strict grammar-style parser, no `unsafe`, no C dependencies beyond
swift-crypto off Apple platforms.

### Parts

1. **JSON.** A strict JSON parser: UTF-8 only, no duplicate keys, depth and size limits, integers
   only where TUF uses integers. Plus a canonical JSON encoder (OLPC canonical form), because TUF
   signs the canonical bytes of `signed`, not the bytes we received.
2. **Metadata types.** Root, timestamp, snapshot and targets, with unknown fields kept for canonical
   encoding and unknown key types rejected.
3. **Signatures.** P-384 (or P-256) through CryptoKit / swift-crypto. Key IDs are recomputed from the
   key, never trusted from the file.
4. **The update workflow** from section 5 of the TUF specification:
   - start from the root bundled in the app, or the newer trusted root saved from the last check;
   - fetch `N+1.root.json` one version at a time; each new root must be signed by the threshold of
     both the old and the new root; stop at a fixed maximum number of steps;
   - timestamp: signed, not expired, version not lower than the saved one;
   - snapshot: hash and version match the timestamp, not expired, no targets file goes backwards;
   - targets: version matches the snapshot, not expired;
   - target files: length and hashes match before anything is opened.
5. **Version floor.** Offer a target only if its `version` is higher than the running app's
   `VERSION` and not lower than the highest version this install has seen. TUF stops old
   *metadata*; this stops an old *build* listed in valid metadata.
6. **Saved state.** The trusted root, timestamp, snapshot and targets, and the highest version seen,
   in the app's data directory. Written atomically.
7. **Limits.** Maximum sizes: root 512 KiB, timestamp 16 KiB, snapshot and targets 1 MiB. The
   target's own `length` for downloads.

### Testing

- Unit tests for the parser and canonical encoder, including the spec's tricky cases (duplicate keys,
  non-canonical numbers, invalid UTF-8, deep nesting).
- [tuf-conformance](https://github.com/theupdateframework/tuf-conformance): the official
  client test suite. It drives a client CLI, so we add a small `serein-tuf` command-line target and
  run the suite in CI. Its rollback, freeze, key rotation and mix-and-match cases are the main
  evidence that the workflow is right.
- Fixture repositories made with tuf-on-ci or python-tuf, committed with their expected verdicts.

### Where it runs

The checker handles untrusted input before any signature is checked, so it runs in its own
sandboxed worker, like the link-preview fetcher:

| Platform | Worker | Allowed |
|---|---|---|
| macOS | `SignalUpdateChecker.xpc` (Seatbelt profile) | Network to the update host only, port 443; no keys, no user data; its own state directory |
| Linux | A worker under the supervisor, with Landlock and seccomp | Same |
| Windows | An AppContainer worker | Same |

The worker returns only a verified result to the app: "no update", "update X.Y.Z available"
(target name, length, hashes), "a downloaded file at this path verified", or an error kind. The
app never parses metadata itself.

### Privacy

An update check tells our host the user's IP address and when they checked.

- Requests carry no version, device or account identifier, no cookies and no custom headers. Every
  client asks for the same files.
- Use an ephemeral URL session with no cache shared with the rest of the app.
- Check once a day at a random time, plus once at startup after a random delay.
- Do not route update checks through Signal's servers.

## macOS

### Stage 1: check and notify (no Developer ID needed)

- The checker finds a newer version and the app shows the `DialogUpdate` banner, with links changed
  to our release page.
- The user downloads and installs by hand, as today.
- This already gives rollback and freeze protection on the "is there an update" question, and the
  release page can show the TUF-verified hash.

### Stage 2: install in place (needs a Developer ID)

What gets in the way without a Developer ID:

- The app is sandboxed and cannot replace `/Applications/Serein.app`.
- Files a sandboxed app downloads are quarantined, and Gatekeeper blocks an ad-hoc-signed image.
- App Management protection (macOS 13 and later) lets one app modify another's bundle only if both
  have the same Team ID; ad-hoc builds have none.
- The database key in the keychain (`KeychainKeyStore`) is tied to the app's code signature. For
  ad-hoc builds that signature changes with every build, so an update can lose access or prompt.

With an Apple Developer Program membership ($99 a year):

1. The checker downloads the disk image into its own directory and checks length and hashes against
   the TUF target.
2. A small installer helper outside the app sandbox (a separate signed executable, kept minimal)
   receives the path. Before touching anything it checks:
   - the hashes again;
   - the new app's code signature, its designated requirement and our Team ID;
   - that `CFBundleShortVersionString` is higher than the installed one;
   - the minimum macOS version.
3. It swaps the bundle atomically (copy next to the old one, then swap), and the app relaunches.
4. If any check fails, the old app stays and the banner says why.

Sparkle does the installing part well, but it is Objective-C, has no TUF, and would bring a large
amount of code into the trust path. A focused helper is smaller.

## Linux: Flatpak

### Why Flatpak

- The Flatpak sandbox wraps our own sandbox. Landlock and seccomp both stack, so
  `DesktopSandbox.c` keeps working inside it.
- Installed files are read-only to the app, so a compromised app cannot rewrite itself.
- The Linux port already uses desktop portals for files.

AppImage was the alternative. It has simple updates: one file, a perfect TUF target. But it has no
outer sandbox, a compromised process can rewrite its own file, it needs FUSE 2 (missing on newer
distributions by default), and desktop integration is manual.

### How TUF pins the build

An OSTree commit is a hash tree: its checksum covers every file. TUF lists the commit checksum for
each architecture and channel. Uptane (automotive updates) uses the same pattern.

### In-app flow (the default)

1. The checker runs TUF and gets the signed commit for this architecture and channel. Expired
   metadata or a lower version: stop and warn.
2. The app opens an update monitor on the Flatpak portal (`org.freedesktop.portal.Flatpak`,
   `CreateUpdateMonitor`). Its `UpdateAvailable` signal reports `running-commit`, `local-commit` and
   `remote-commit`.
3. The app calls `Update()` only if `remote-commit` equals the TUF commit and the version is higher.
   Otherwise it reports that the repository is serving a build TUF does not list.
4. After the restart, the app checks that the commit in `/.flatpak-info` is the TUF commit, and
   warns loudly if not.

This needs no extra Flatpak permissions.

Remaining gap: the portal can only say "update to the remote's latest", not "update to commit X".
A server that changes its answer between steps 3 and 4 could install a different commit. That commit
still needs a valid GPG signature from our repository key, and we expect Flatpak to refuse a commit
older than the installed one (to confirm). Step 4 catches it, but only after the fact.

### Strict option: host-side updater

A systemd user timer, installed outside Flatpak, runs the TUF check and then
`flatpak update --commit=<TUF commit> <app-id>`. That closes the gap, but users have to install
something outside the Flatpak. The app itself cannot do this: talking to `org.freedesktop.Flatpak`
would be a sandbox escape. Offer it as an option, not the default.

### Repository

- An OSTree repository built with `flatpak build-export`, served as static files from the same host
  as the TUF metadata.
- GPG signing stays on as the second check. The key can live on the OpenPGP part of the same
  YubiKey (TUF uses its PIV part).
- First install from a `.flatpak` bundle built with `--repo-url`, so later updates come from our
  repository.

### To solve before the first Flatpak

- **App ID.** It is permanent once published. Pick the final one now, for example
  `io.github.drwhax.Serein` or a domain we own, not `org.signalsafe.SignalSafe`.
- **Workers.** The Linux build runs seven socket-activated workers under a supervisor
  (`serein-session.py`, a systemd user service in the Debian setup). Inside Flatpak there is no
  systemd: the supervisor becomes the entry point, and Python has to come from the runtime.
- **Polkit.** `org.signalsafe.SignalSafe.policy` cannot be installed from a Flatpak. The "confirm it
  is you" prompt before showing keys or exporting needs another mechanism.
- **Secrets.** Secret Service from inside Flatpak goes through the Secret portal or a
  `--talk-name=org.freedesktop.secrets` permission (Flathub reviewers question the latter).
- **Swift.** We need a Swift SDK extension for the Flatpak runtime that matches our toolchain, or we
  build the toolchain into the SDK ourselves.

## Windows

- **Package:** MSIX. It installs into the protected `WindowsApps` folder, so the app cannot rewrite
  itself. Windows checks the package signature, requires the same publisher for updates, and refuses
  lower versions by default.
- **Flow:** the checker verifies TUF and downloads the `.msix`. The app checks the hashes and calls
  `PackageManager.AddPackageAsync` (WinRT; reachable from Swift with swift-winrt). No administrator
  rights and no helper process are needed.
- **Signing:** code-signing keys must be on hardware since 2023, and new publishers get SmartScreen
  warnings. Options:
  - SignPath Foundation: free code signing for open-source projects, from CI. Probably the best fit.
  - Azure Trusted Signing: cheap, but who may use it is limited by country and by individual versus
    organisation. Check whether we qualify.
  - A certificate on a FIPS YubiKey: separate purchase; not the TUF YubiKey.
- **Rejected:** a per-user install in `%LOCALAPPDATA%` (how Signal Desktop does it). Simpler updates,
  but the app can rewrite its own files, as with AppImage.

For the Windows port in general, the same layers will need Windows counterparts: AppContainer or
restricted tokens for each worker (macOS Seatbelt / Linux Landlock and seccomp), DPAPI or Credential
Manager for the database key, and Windows Hello (`UserConsentVerifier`) for the polkit prompt.

## In the app

- **Banner:** reuse `DialogUpdate`. Change the links to our release page and the wording through
  `Rebrand`. States: available, downloading, ready to install, cannot update (with the reason).
- **Settings:** turn on `isAutoDownloadUpdatesSupported` in TUF-channel builds. "Check for updates"
  can be switched off; "download automatically" is a second switch.
- **Expired or missing metadata:** a quiet notice ("Serein could not check for updates since …").
  Never block messaging because of the updater.
- **Repository serving a build TUF does not list (Flatpak), or a failed signature check:** a clear
  warning; do not install.

## Release process

`Tools/release-binary.sh` and friends gain these steps:

1. Build and sign the dmg, MSIX and Flatpak commit as today, per platform.
2. Open a pull request on the TUF repository adding the targets (file names, lengths, hashes,
   custom fields; the OSTree commit for Flatpak).
3. Sign the targets role with the YubiKey (`tuf-on-ci-sign`).
4. Merge. CI re-signs snapshot and timestamp and publishes metadata, files and the OSTree repository.
5. The existing follow-up still applies: pin the MacPorts Portfile to the tag's commit.

## Key ceremony and recovery

- Generate the P-384 keys on YubiKeys A and B (PIV). Record the public keys and serial numbers.
- Create the online key in the KMS. Only the publishing CI job may use it.
- Initialise the repository with tuf-on-ci: root signed by A, listing A and B; targets signed by A;
  snapshot and timestamp by the online key.
- Put the first `root.json` into the app bundle as the trust anchor.
- Store B offline, somewhere else.
- **Lost or broken A:** sign a new root with B that replaces A with a new key, and re-sign targets.
- **Leaked online key:** sign a new root with A that replaces it. Clients pick it up on their next check.
- Renew root once a year and targets every quarter; put the dates in a calendar.

## Work, in order

1. Decide on P-384 vs P-256 after testing tuf-on-ci's signers and the KMS.
2. Swift client: JSON parser, canonical encoder, metadata types, workflow, saved state; unit tests;
   `serein-tuf` CLI and tuf-conformance in CI.
3. TUF repository with tuf-on-ci, the YubiKey ceremony, publishing to static hosting.
4. macOS stage 1: `SignalUpdateChecker.xpc`, banner, settings, `SereinUpdateChannel` in
   `release-binary.sh`.
5. Apple Developer Program, Developer ID signing and notarisation in `release-binary.sh`.
6. macOS stage 2: installer helper.
7. Flatpak: app ID, manifest, supervisor, secrets and polkit replacement, OSTree repository, portal
   flow.
8. Windows: MSIX, signing through SignPath (or another option), `PackageManager` flow. Coordinate with
   the Windows port.

## Open questions

- Does tuf-on-ci's YubiKey signer accept P-384? Does its KMS signer?
- Which KMS will hold the online key?
- What is the domain for `update-check`, and which host serves it?
- Does Flatpak refuse a remote commit older than the installed one when updating through the portal?
- Do we also publish to Flathub later, as a separate channel?
- Do we qualify for SignPath Foundation or Azure Trusted Signing?

# Releasing niivo mail

Releases are GitHub Releases on this repository. Each release carries two files:

- `niivo-mail-<version>.zip`: the Developer ID-signed, notarised and stapled app, zipped with `ditto`.
- `appcast.xml`: the Sparkle feed. It has a single item, the zip, with its EdDSA signature.

The app's `SUFeedURL` is `https://github.com/rdbartram/niivo-mail-mac/releases/latest/download/appcast.xml`. GitHub
always resolves that to the newest release's `appcast.xml`, so publishing a release is all it takes to ship an update.
Sparkle installs an update only when both of these hold:

1. The zip's EdDSA signature verifies against `SUPublicEDKey` in the running app.
2. The new app's code signature matches the installed app's: same Developer ID team.

## One-time setup

1. **Generate the Sparkle signing key.** The tools come with the SwiftPM artifact:

   ```bash
   swift package resolve
   .build/artifacts/sparkle/Sparkle/bin/generate_keys
   ```

   The private key goes into your **login keychain** (service `https://sparkle-project.org`, account `ed25519`), and
   the tool prints the public key. Running it again prints the existing key and doesn't replace it. Use one key for
   the app's whole life. If you lose the private key, you can't ship updates to existing installs.

2. **Put the public key in `build.env`.** That file is git-ignored and also holds `NIIVO_CLIENT_ID` /
   `NIIVO_TENANT_ID`:

   ```bash
   SPARKLE_PUBLIC_KEY=<the base64 key generate_keys printed>
   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
   TEAM_ID=TEAMID
   NOTARY_PROFILE=<notarytool keychain profile>     # xcrun notarytool store-credentials <name> ...
   PROFILE=signing/<name>.provisionprofile          # Developer ID provisioning profile for the app ID
   ```

   The public key isn't a secret. It's kept out of the scripts so a fork builds against its own key and feed. Forks
   also set `SPARKLE_FEED_URL`.

3. **Back up the private key** to your password manager, then delete the export file:

   ```bash
   .build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle-private-key.txt
   # store the file's contents in 1Password, then:
   rm -P sparkle-private-key.txt
   ```

   To restore it on another Mac, run `generate_keys -f <file>`. Never commit the key, never paste it into CI logs, and
   never pass it with `-s`.

## Cutting a release

From a clean `main` that has been pushed:

```bash
VERSION=0.2.0 ./scripts/release.sh --dry-run     # build, sign, notarise, zip, sign_update, appcast; no publish
VERSION=0.2.0 ./scripts/release.sh               # same, then gh release create v0.2.0
```

`scripts/release.sh` does the following, in order:

1. Refuses to run if the working tree is dirty. For a real release it also refuses if `HEAD` isn't on a remote branch
   or the tag already exists.
2. Checks that the keychain's Sparkle public key (`generate_keys -p`) equals `SPARKLE_PUBLIC_KEY`. A mismatch would
   ship an app whose updates every existing install rejects.
3. Runs `scripts/bundle.sh release` with `VERSION`, `BUILD_NUMBER`, `SIGN_IDENTITY`, `TEAM_ID` and `NOTARY_PROFILE`.
   That builds, strips, embeds and signs Sparkle inside-out (`Autoupdate`, `Updater.app`, then the framework), signs
   the app with hardened runtime and a timestamp, notarises, staples and runs `spctl --assess`.
4. Zips the app with `ditto -c -k --sequesterRsrc --keepParent`.
5. Runs `sign_update -p` on the zip. The private key is read from the keychain and never printed. The script then
   verifies the signature.
6. Writes `appcast.xml`, which records `sparkle:version` = `CFBundleVersion`, the short version, the minimum macOS,
   the length and the signature.
7. Runs `gh release create v$VERSION` at the built commit and marks it as latest. It uploads the zip and
   `appcast.xml`. Notes come from `RELEASE_NOTES=<file.md>` if given, otherwise from `--generate-notes`.

Output goes to `build/release/<version>/`, or to `RELEASE_DIR` if you set it.

### Versions

- `VERSION` becomes `CFBundleShortVersionString`, the version people see.
- `BUILD_NUMBER` becomes `CFBundleVersion`. **Sparkle compares this one**, so it must strictly increase from one
  release to the next. It defaults to `git rev-list --count HEAD`, which only goes up on a linear `main`. Set it
  explicitly if you ever release from another branch or rewrite history.

### What a release does not include

`release.sh` sets `BUNDLE_MIP=0` unless you override it. Redistributing the MIP SDK requires Microsoft's IPIA, so
read `docs/MIP.md` before you change that.

## Existing installs

Builds from before Sparkle have no updater. Their users have to install the first Sparkle-enabled release by hand:
download the zip from Releases and replace the app in `/Applications`. Every later release arrives through
**Check for Updates…** or the automatic check.

## Managed Macs

These keys go in the app's preference domain, through an MDM configuration profile:

| Key | Effect |
|---|---|
| `disableUpdates` (Bool) | `true` turns the updater off: no checks, no menu item. Settings says updates are managed by your organisation |
| `SUEnableAutomaticChecks` (Bool) | Forced: Sparkle uses it and the Settings toggle is locked |

## Provisioning profile (required)

The app has restricted entitlements (`keychain-access-groups` for MSAL, `application-identifier`). macOS only
allows them with an embedded provisioning profile that grants the same app identifier; without it the app is killed
at launch (SIGKILL, exit 137) before any of our code runs. Gatekeeper, `spctl` and notarisation all pass such a
build, so `release.sh` has its own launch gate: it refuses to publish without a matching, unexpired embedded profile.
v0.1.0 shipped without one and doesn't start; v0.1.1 is the first working release.

## Release builds and sample data

A release build (`scripts/bundle.sh`, default `CONFIG=release`) never opens sample data on its own: `--fixtures`,
the unconfigured → fixtures fallback and the `CC_TOKEN_FILE` dev token exist only under `#if DEBUG`
(`AppModel.start`). An unconfigured release lands on the sign-in screen's "not configured" state. The fixture services
still compile into release, because `--theme-preview` / `--render-icon` (`ThemePreview.isRunning`) render on
synthetic data in every build; both are explicit command-line flags, never a fallback. The bundled `OfficeMCP` has
its own explicit `--fixtures` (default) / `--token-file` switch. An ad-hoc signed release can't sign in (MSAL's
keychain cache fails with -34018 without entitlements); `scripts/bundle.sh debug` gives an ad-hoc build with
`--fixtures`.

## Mail read probe (real tenant, read-only)

`MailReadProbe` checks the Graph query shapes the mail client relies on (BACKLOG UNVERIFIED items) against your own
mailbox, before a release. It is **read-only by construction**: every request goes through one allow-list
(`Sources/MailProbeKit/ProbeClient.swift`) that permits GET on `https://graph.microsoft.com/{v1.0|beta}/me/…` and a
single POST, `/v1.0/me/getMailTips`. MailTips is a POST by API shape but a query: it returns recipient information
and sends, stores or changes nothing (the probe asks about your own address only). Everything else — PATCH, PUT,
DELETE, any other POST (`/sendMail`, `/send`, `/reply`, `/move`, `$batch`, recall, draft create), other users,
`$value` (raw MIME) — is refused before a request is built. `$batch`-only shapes (per-sub-request `Prefer`, the
list-header prefetch) can't be checked under that rule; the probe checks the same query as a single GET instead.

Output is one line per check: `PASS` / `FAIL` / `SKIP` (no input, e.g. no meeting invite in the sampled mail) /
`AUTH` (401/403: token or consent, not a verdict on the query), the HTTP status, Graph's `error.code`, and counts or
schema key names. It never prints subjects, bodies, addresses, ids, URLs or Graph error messages.

```sh
swift run MailReadProbe --self-check        # stub only: proves the allow-list refuses writes; no token, no network
python3 scripts/devtoken.py --mail-read <tenant_id> <client_id> /tmp/mail-probe.token [login_hint]
CC_TOKEN_FILE=/tmp/mail-probe.token swift run MailReadProbe
rm /tmp/mail-probe.token
```

`--mail-read` asks for `User.Read Mail.Read MailboxSettings.Read` only; the app registration needs those delegated
permissions consented (and `http://localhost` as a public-client redirect, as for the other dev tokens). Checks: `/me`,
inbox folder `$select`, list `$select` + label `$expand`, the reader's lean cast-qualified eventMessage `$select`
on a plain message and on an invite, the documented `$expand=microsoft.graph.eventMessage/event`, headers selects,
inbox delta (first page, last 7 days), getMailTips, inferenceClassification overrides, search folders,
mailboxSettings regional format and automatic replies, master categories, the well-known archive folder, beta
`mentionsPreview/isMentioned`. Exit code 1 on any FAIL or AUTH. First live run 2026-12-08 (owner's mailbox, before 0.3.0): 18 pass, 0 fail, 0 skip,
0 auth. One note: the lean cast-qualified invite `$select` came back without `location` (`missingCastProps=[location]`).

## Not verified yet

- Notarisation of the re-signed Sparkle helpers (`Autoupdate`, `Updater.app`) hasn't been tested end to end. The
  signing order follows Sparkle's documentation, but only a real Developer ID run with `notarytool` proves it. On the
  first release, run `xcrun notarytool log <id>` if the submission is rejected.
- Sparkle's XPC services are removed from the bundle because the app isn't sandboxed. Sparkle's sandboxing guide
  allows this. If the app is ever sandboxed, restore them and sign `Installer.xpc`, then `Downloader.xpc` with
  `--preserve-metadata=entitlements`, before `Autoupdate`. Also set `SUEnableInstallerLauncherService`.

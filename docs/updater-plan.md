# Update checks and installs — plan

Status: approved 2026-12-01 and implemented 2026-12-02 (owner accepted every recommendation below; the feed lives at `appcast.xml` on `main`). Code: `Sources/AmidApp/SparkleUpdateService.swift`, `UpdateService.swift`, `Sources/AmidCore/Updates/UpdatePolicy.swift`, the update rows in Settings, onboarding and the menu panel, and `scripts/release/`. The local end-to-end install and the 30-minute run with Sparkle linked are recorded in the [refresh evidence](evidence/refresh-2026-12.md) once done.

Decisions made during implementation:

- **XPC services removed.** Amid is not sandboxed, so Sparkle's Installer and Downloader services are unused; Sparkle's sandboxing guide allows removing them. Packaging deletes `XPCServices`; Autoupdate and Updater.app stay.
- **Helpers signed without entitlements.** Sparkle's code-signing guide preserves entitlements only for Downloader.xpc. Autoupdate's bundled `com.apple.application-identifier` entitlement is therefore dropped, and the bundle check requires no entitlements on any signed item.
- **Scheduled checks refused in code.** Besides the Info.plist keys and `automaticallyChecksForUpdates = false`, the updater delegate rejects Sparkle's background checks outright.
- **Release notes as plain text** (`<description sparkle:descriptionFormat="plain-text">`); Sparkle never fetches a notes page.
- **The bundled feed always wins.** Sparkle would read a `SUFeedURL` saved in user defaults before Info.plist; Amid clears any saved URL and supplies the bundled one itself. The only override is a launch argument for local tests, `--update-feed http://127.0.0.1:<port>/appcast.xml`, which accepts plain HTTP on 127.0.0.1 only; that feed still has to carry Amid's signature.
- **Found and skipped updates are remembered** across restarts, offline, with the channel of the build that found them; a build on another channel drops them. Check Now also shows a build the person skipped; the weekly check does not, and reports it as skipped rather than up to date.
- **Quit waits** up to 15 seconds for a Clear or a confirmed Stop already under way, so the Clear reaches the store and the Stop records its result. No held relaunch runs once quit begins.
- **The update key trusts generate_keys only.** The first `sign_update` run from a checkout asks for the login password; choose Always Allow.
- **One signed DMG instead of a ZIP** (owner decision, 2026-12-02, replacing decision 3). `Amid.dmg` is both the GitHub download and the Sparkle enclosure, as in Within: Finder's drag-to-Applications window with a background and `Read Me First.txt`, signed with Developer ID as `com.madeordinary.amid.diskimage`, notarized and stapled, with the stapled app inside. With `SUVerifyUpdateBeforeExtraction`, Sparkle documents a Developer ID–signed disk image as the only archive that may change EdDSA keys. Amid's feed must still verify with the current key, and with `SUSignedFeedFailureExpirationInterval` 0 a feed failure never expires, so a lost key still means one manual reinstall; the encrypted key backup is the recovery plan. Release order: `sign.sh`, `notarize.sh` (the app), `finish.sh` (staples the app), `dmg.sh` (builds, signs, notarizes, staples and verifies the image and writes `SHA256SUMS`), `make-appcast.py` (with `AMID_TEAM_ID`), upload `Amid.dmg` and `SHA256SUMS` to a draft release, download them again and run `check-release-assets.py` against the new feed, and only then publish the release and push the feed. Bytes that replace anything already published always get a new build number. Building the image needs a logged-in session, and macOS asks once to let the terminal control Finder.

## Goal

Let people who run a published Amid build learn about and install a newer one, as Within does, without weakening Amid's offline and privacy promises. PRD §2 and §7 allow "optional manual/automatic updates … after user choice" with a published domain and field list. Today Amid makes no network requests; Settings and onboarding say so ([SettingsScreen.swift](../Sources/AmidApp/SettingsScreen.swift)), and `HistorySettings.updateChecks` exists but is unused.

## Design

Sparkle 2 does both the check and the install, from **one signed feed at a fixed URL**. Both reviews recommended this over Within's separate GitHub API checker: it avoids the API's 60-requests-per-hour limit and its creation-ordered paging, needs no second network path, and supports previews through a channel.

- **Feed.** One `appcast.xml` at a fixed HTTPS URL (owner decision 6). Each item carries the version, build, minimum macOS 15, archive URL, length, the archive's EdDSA signature and short notes inline in `<description>`. Preview builds are tagged `<sparkle:channel>preview</sparkle:channel>`. The feed itself is EdDSA-signed (`SURequireSignedFeed`), so no item, URL or notes can be altered in transit. No `releaseNotesLink`, so Sparkle never loads a web page; an optional browser-only full-notes link opens only when clicked.
- **Check.** "Check for Updates" in Settings calls Sparkle's metadata-only probe (`checkForUpdateInformation()`), and the optional weekly check (off by default) does the same. The weekly choice is `HistorySettings.updateChecks`. The last attempt time and the last build announced are stored beside it (decoded with defaults, so older manifests load unchanged). Amid's own scheduler runs the weekly probe only while monitoring is active, never while paused, locked, asleep, clearing or quitting, and at most once a week across launches. A found update shows as one in-app notice per build.
- **Install.** "Install Update…" runs Sparkle's normal update session after an explicit click. Sparkle downloads the archive, verifies the EdDSA signature before extraction (`SUVerifyUpdateBeforeExtraction`), and asks before relaunching. Automatic checks and downloads are disabled both in Info.plist and in code at startup (`automaticallyChecksForUpdates = false`, `automaticallyDownloadsUpdates = false`), because Sparkle's user defaults can override Info.plist. `SUEnableSystemProfiling` is false. `SUSignedFeedFailureExpirationInterval` is 0, so an invalid feed is always rejected.
- **Verification builds.** `--verification` and `--performance-verification` never create the updater and never touch the network.
- **Relaunch.** `applicationShouldTerminate` stays authoritative: it returns `.terminateLater` and replies only after `prepareToQuit()` finishes. `shouldPostponeRelaunchForUpdate` defers while a Clear, a settings import or save, or a Stop confirmation is in progress, and the stored install handler is invoked exactly once when they finish. Sparkle may skip that callback, so correctness never depends on it.
- **Keys.** An Amid-only EdDSA key, generated and used with `--account com.madeordinary.amid` (never Sparkle's default account, which Within's tools could also use on this Mac). Every signing run first checks that the Keychain key matches `SUPublicEDKey`. The private key stays in the release owner's login Keychain with an encrypted offline backup whose restore is tested; it is never committed or uploaded. If the key is lost, users reinstall manually once; the manual path is documented.

## Network and privacy disclosure

Published before any traffic and shown with the onboarding and Settings choices:

- **Check:** one HTTPS GET of the feed URL. The request carries Sparkle's user agent (`Amid/<version> Sparkle/<version>`) and the IP address; no identifiers, history, process or project data.
- **Install (only after a click):** the disk image from `github.com/madeordinary/amid/releases/download/<tag>/Amid.dmg`, which GitHub redirects to its release-asset servers (`release-assets.githubusercontent.com`, historically `objects.githubusercontent.com`). Same user agent and IP address.
- **Local writes:** Sparkle's preferences in Amid's user defaults (update-session state, no measurements) and temporary update files.

Tests capture actual app and helper traffic: none with checks off through launch, sampling and quit; exactly the feed request during a check; nothing after cancelling; only the listed hosts through an install. A `sandbox-exec` network-deny GUI run confirms monitoring works with no network.

## Changes

- **Package.swift:** Sparkle as a SwiftPM `binaryTarget` pinned by URL and checksum (Within uses 2.10.1), linked only into `AmidApp`, with an `@executable_path/../Frameworks` rpath. Confirm `scripts/test.sh` still runs `AmidAppTests` (dyld rpath) and ad-hoc packaging still verifies. First runtime third-party dependency: update `docs/dependencies.md` and ship Sparkle's full license notices in Resources.
- **App:** an `UpdateController` wrapping `SPUStandardUpdaterController` (created on first use, never in verification modes), the weekly scheduler, Settings rows replacing the "no update endpoint" text, the onboarding choice (off by default), the notice UI with VoiceOver labels, and `Localizable.strings` entries.
- **Info.plist:** `SUFeedURL` (the fixed feed), `SUPublicEDKey`, `SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`, `SUSignedFeedFailureExpirationInterval` 0, and `SUEnableAutomaticChecks`, `SUAllowsAutomaticUpdates` and `SUEnableSystemProfiling` false.
- **Packaging:** `scripts/package.sh` copies `Sparkle.framework` with `ditto` (preserving its symlinks) into `Contents/Frameworks`. Amid is not sandboxed, so Sparkle's `XPCServices` are either removed or re-signed with `--preserve-metadata=entitlements`; decided during implementation against Sparkle's documentation and recorded.
- **Signing and release script (in the repo):** add the bundle verifier now kept privately (`check-bundle.py`: code inventory, architecture, minimum OS, imported libraries, rpaths, Developer ID, hardened runtime, timestamp, no unexpected entitlements, fixture pins) and extend its inventory to Sparkle's executables. Order: sign Sparkle's nested code inside-out; sign the fixture and regenerate its SHA-256 and CDHash pins; sign the app; verify; notarize; staple the app; build `Amid.dmg` around it, sign it with Developer ID, notarize and staple it (changed from a ZIP on 2026-12-02; see the decisions above); then `SHA256SUMS`, `sign_update --account com.madeordinary.amid` on those exact bytes with verification, the feed item, and a signed and verified `appcast.xml`. When removing the Xcode toolchain rpath, keep `@executable_path/../Frameworks`. Publish only after downloading the uploaded assets and checking them against the new feed with `check-release-assets.py`.

## Verification

- Unit tests: feed-item selection by build and channel, the weekly scheduler (off by default; never while paused, locked, asleep, clearing or quitting; at most weekly, persisted across launches), relaunch postponement and the single invocation of the install handler, and the new settings fields' backward decoding.
- Local end-to-end on the mini, served over loopback HTTP (Sparkle rejects `file://` feeds): a tampered archive, a feed signed by another key and an unsigned feed are all refused; a valid update installs and relaunches.
- History continuity through a real replacement, Developer ID build N → N+1 with the same designated requirement, bundle ID, store path and Keychain service and account: a known encrypted row, an alias and the fixture's Stop pins survive; new rows commit after relaunch; a quit during Clear or a settings import does not lose preferences; a locked Keychain fails closed and a retry succeeds without replacing the key; the login item survives.
- Release gates: a quarantined clean-Mac install and an in-place upgrade on macOS 15; a 30-minute CPU and memory run with Sparkle linked (≤ 0.5% of one core, ≤ 150 MiB); README, dependencies, beta plan and release-gates updates.

## Constraints and risks

- Existing installs (0.1.0 build 2) have no updater; anyone on it updates by hand once. Making the first public release the updater build avoids stranding anyone.
- Sparkle adds a few megabytes, several signed executables and a first-build SwiftPM download; notarization covers them in the same submission.
- Losing the update key forces one manual reinstall for every user.

## Owner decisions

Recommendations from both reviews in brackets.

1. Adopt pinned Sparkle (MIT) as Amid's first runtime dependency, for in-app installs. [Yes. The alternative is check-only with a browser download, which needs no dependency but makes users install by hand.]
2. Generate an Amid-only update key in the login Keychain with an encrypted offline backup. [Yes, with a tested restore.]
3. ZIP or DMG. [Keep ZIP.] Changed by the owner on 2026-12-02: one signed DMG, matching Within.
4. Preview channel. [Preview builds see previews and stable releases; stable builds see only stable releases.]
5. Publish the draft 0.1.0 (2) now, or make the first public release the updater build. [Wait for the updater build.]
6. Where the fixed feed lives: a file on `main` served from `raw.githubusercontent.com`, GitHub Pages, or a fixed release asset.

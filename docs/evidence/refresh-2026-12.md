# December 2026 refresh on the M1 Mac mini

Source branch `refresh/2026-12`, built from `main` at `3a45aa9` on 2026-12-01. Host: the 16 GB M1 Mac mini, macOS 27.2. Measurement builds were local ad-hoc builds. Build 2 was Developer ID signed and notarized for local use. Build 4, which adds updates, was published on 2026-12-03 as the GitHub release `v0.1.0-build4`. Build 5, which shows the Dock icon only while an Amid window is open, was published on 2026-12-05 as `v0.1.0-build5` and reached build 4 through the signed feed.

## What changed

- **Correct top-of-app readings.**
  - Memory pressure is read from `kern.memorystatus_vm_pressure_level` each sample. Previously the app showed an unknown level while macOS reported warning.
  - Memory used follows Activity Monitor's definition: app + wired + compressed.
  - The menu bar shows numbers, never a status word.
  - Overview shows CPU, memory used (with pressure and swap), startup disk, and power and heat.
  - "Busiest now" ranks every group by CPU; "Largest now" ranks by memory.
  - CPU that no readable process accounts for is labelled as an estimate.
- **One CPU language.** "% of Mac" plus "cores" (raw ÷ 100), both labelled (M-04).
- **Readable groups.**
  - Kind badges and a kind filter.
  - Simulator runtimes form one group keyed by runtime name.
  - Versioned executables are named after their tool.
- **Tables.** Sortable tables; Ports shows one row per listener and port, keeps each family's address, and adds CPU and memory columns.
- **History.**
  - CPU, memory and swap charts with an "In this range" summary.
  - Gap, cadence, RSS and coverage badges stay inline.
  - Pressure is shown by shape as well as color.
- **Bugs fixed.**
  - Monitoring starts at launch and saves on quit. A preference changed just before quit is saved with the final flush. Nothing samples, saves, records a Stop or starts a benchmark once quit begins.
  - Alerts name their subject and format amounts.
  - CPU averages weight each point over the interval before it, clipped to the rule window.
  - Store errors and transient errors are separate.
  - Overview ports are distinct and sorted.
- **History storage.**
  - Quiet background entities are folded into one "Other quiet processes" row.
  - Bucket plaintext is LZFSE-compressed before AES-GCM (envelope `AMZ1`, manifest v4).
  - Rows keep only minimum and maximum cadence.
  - The entity directory is maintained incrementally.
  - A digest-bound catalog (`catalog.aesgcm`, written at most hourly and on lifecycle events) avoids decoding every bucket at launch. A catalog that does not authenticate only costs decoding.
  - Clear History commits an empty manifest, keeping preferences, before deleting anything. Preferences load from an authenticated manifest even when its rows cannot, so Clear keeps them in that recovery case too.
  - Removing an app exclusion keeps project history. Process-keyed alert and Stop records keep their owner only while the 15-minute memory window covers them and never shows the process in an excluded app. Stop records also remember, in memory only, the app their target was previewed in. Alerts an exclusion removes are not revived later.
- **Collection and alerts.**
  - A verified fast path skips one identity re-read per process when the BSD start time, UID and rusage's own Mach start all match an earlier accepted read. It applies only to the caller's own non-root UID.
  - An exec into a different binary is detected from rusage's executable UUID and refreshes metadata in the same sample.
  - Metadata refreshes reuse the counters just read.
  - Alerts use struct keys, open-event gating and head-index windows.

## Verification

- **Full suite** (`scripts/test.sh`): passed at every commit. The latest integrated run (the review rounds 5–9 commit): 327 run, 26 opt-in skips, 0 failures. Each fix from review rounds 3–9 has a test that was checked to fail with the fix reverted (22 mutation checks for rounds 5–9).
- **Injected C replies.** All pass:
  - 18 system cases;
  - 18 interface cases;
  - 18 process-identity cases: matching start; a replacement between reads; a changed start, microsecond or UID; no expectation; no rusage; a root caller; another user's process; the executable UUID; metadata identity and UID checks.
- **Collection equivalence.** The opt-in full-versus-incremental audit found 0 metadata differences in 13,089 process comparisons.
- **History sizing.**
  - Real snapshots from this host fold 751 groups to 203 rows per minute, about 12 KB stored instead of about 538 KB.
  - A 30-day simulated soak used 17.1 MB without cap shortening. Loading it took 0.23 s with the catalog, versus 9–15 s without.
- **Reviews.** Nine code-review rounds each by Codex and agy (Gemini), plus plan reviews. agy approved round 5; otherwise both asked for revisions, from round 6 on mostly for narrow races around Clear, quit and exclusions. Every finding was fixed, except these, which were declined with reasons:
  - A UID change after the kernel authorizes the rusage read can label one sample's counters with the UID from the opening read. This needs a set-user-ID program changing its effective UID. The counters still come from the same verified process, and the next sample takes the full path. Closing it would bring back the re-read the fast path removes.
  - When rusage is unavailable, the executable UUID is unknown, so cached metadata waits for the 30-second refresh, as before.
  - Restoring both an old catalog and an old generation needs a same-user process, which is outside the encryption guarantee.
  - A preference change made while Clear is still running can be lost: a Settings edit or Pause right after a Keychain unlock can be replaced by the recovered preferences, and Pause pressed during an ordinary Clear followed at once by Quit is not saved. Each needs a second action within the same sub-second Clear.
  - While one of an app's processes is in an excluded project, History refuses that app's alerts, so a notification can arrive without an in-app record. This errs toward privacy and predates the refresh.
  - No test interleaves quit with a refresh suspended in its expiry awaits; there is no injectable suspension point. Both reviewers confirmed the guard by reading it.

## Measurements

Each figure is from a hidden window with a seeded 7-day store, five-second cadence, 30 s warmup and 180 s measurement, with alternating builds. The baseline is `main` with the per-thread profiler added.

| Pair | Build | CPU (% of one core) | Instructions per sample | Peak RSS |
| --- | --- | ---: | ---: | ---: |
| Interim 1 | baseline | 0.736 | 159.1 M | 155.0 MiB |
| Interim 1 | candidate (collection + alerts) | 0.553 | 91.6 M | 105.7 MiB |
| Interim 2 | baseline | 0.744 | 158.1 M | 146.2 MiB |
| Interim 2 | candidate | 0.559 | 100.9 M | 102.0 MiB |
| Final 1 | baseline | 0.752 | 159.3 M | 150.6 MiB |
| Final 1 | candidate (+ history rework) | 0.575 | 88.0 M | 97.0 MiB |

A per-thread profile showed the main thread at 2–3 ms per sample. The pipeline stages on cooperative-pool threads carry the rest, and more than half of that time runs on efficiency cores on this busy host. Instruction counts vary about ±1.6% run to run; CPU time varies about ±7%.

### 30-minute acceptance runs

The PRD gates are at most 0.5% of one core over 30 minutes and at most 150 MiB resident. Each run used the same hidden setup with a fresh seeded 7-day store, 30 s warmup and 1,800 s measurement. All three completed with no invalid reasons and a longest gap of 5.6 s.

| Build | Host load (1 min, start → end) | Samples | CPU (% of one core) | CPU per sample | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: |
| `d382f81` candidate | 19.2 → 3.6 | 342 | 0.524 | 27.7 ms | 148.5 MiB |
| baseline (`main` + profiler) | about 2 → 1.5 | 348 | 0.542 | 28.1 ms | 153.9 MiB |
| **`fc5a967` final** | about 3 → 6.9 | 342 | **0.451** | 23.7 ms | **103.9 MiB** |

- **Host load moves CPU time.** The same baseline measured 0.74–0.81% in 180 s runs on a busy host and 0.542% over 30 minutes on a quiet one. The first candidate run started under load 19, so it is not a fair pair with the baseline.
- **Comparable pairs.** The 180 s pairs above alternated builds under similar load.
- **Final run.** The final build meets both gates on this M1 mini.
- **Memory is bounded.** An RSS trace of the final run, sampled every 30 s, stayed between 52 and 103 MiB with no upward trend. Peak RSS includes the synthetic seed import at startup and varies between runs (148.5 MiB in the first candidate run).
- **Not a reference-hardware result.** This is one host, ad-hoc signed, with the user's own apps running.

## Developer ID build

Source `2ba6a9b` (0.1.0 build 2) was exported clean and packaged with `scripts/package.sh`. The full suite ran on the same source: 327 run, 26 opt-in skips, 0 failures, plus the 54 C cases.

- **Signing.** Developer ID Application, Made Ordinary LLC (team `2GU4BWLR52`): the fixture first, then its SHA-256 and CDHash pins regenerated, then the app. Hardened runtime, secure timestamp, no entitlements. The Xcode toolchain search path was removed from the executable before signing.
- **Notarization.** Apple accepted the submission with no issues, and the ticket covers both executables. The ticket is stapled and validates.
- **Distribution checks.** A fresh extraction of the final ZIP passed strict signature verification, staple validation, Gatekeeper (`accepted`, `source=Notarized Developer ID`) and `syspolicy_check distribution`.
- **Installed copy.** Installed to `/Applications/Amid.app`; Gatekeeper accepted it. The signed fixture check against the installed copy accepted the stored pins, refused a wrong running-code pin with zero signals, sent one confirmed SIGTERM, found the endpoint gone, and sent nothing on a repeated confirmation.
- **Launch.** A hidden verification launch on the locked screen recorded no samples, because monitoring pauses while the screen is locked. Repeated on the unlocked mini against the installed copy, the signed app loaded its temporary verification storage, completed a 30-second run with 6 accepted samples, none unavailable and no invalid reasons, and quit. That window includes startup and has no warmup (1.89 CPU seconds over 31.7 s, 84.5 MiB peak RSS), so it is not a budget measurement.
- **Keychain.** On the first normal launch the owner chose a retention period, and the app created its history key in the login Keychain. After quit and relaunch, the relaunched process read the key without a prompt and committed the encrypted manifest and minute generations about 30 seconds later. No errors were logged.
- **Hashes.** ZIP SHA-256 `6f244b6a9f4d6e6e2ed4950d546f248df988a021141917614da67c85bb471a52`; executable SHA-256 `d3e087032b39bfcfd951ec4ad6019d2bc116fa2606997a84855e31bc09681064`. The binary stays local.
- **Not re-measured.** The 30-minute figures above are from the ad-hoc `fc5a967` build. Review rounds 5–9 changed Clear, exclusion, quit and alert handling, not collection.

## Updater build (0.1.0 build 4)

Source `f88f397` adds update checks and installs with Sparkle 2.10.1, pinned by checksum, and ships one `Amid.dmg`. The app source is identical from `7b3969a` to `f88f397`; only release scripts and documents changed, so the update test and the 30-minute run below, made with earlier signed builds of that source, apply to it. The [updater plan](../updater-plan.md) records the design and the owner's decisions. Codex and agy reviewed the change in four rounds, and every finding was fixed. One fix, quit waiting for a Clear already under way, is verified by reading: the store actor always runs the Clear first in tests, so the race cannot be forced.

- **Tests.** The full suite at `f88f397`: 341 run, 26 opt-in skips, 0 failures.
- **Signing.** Clean export, `scripts/package.sh`, then `scripts/release/`: Sparkle's Autoupdate and Updater, the framework, the fixture (with its pins regenerated) and the app, inside out, with Developer ID, hardened runtime, secure timestamp and no entitlements. Sparkle's XPC services are removed because Amid is not sandboxed.
- **Two notarizations.** Apple accepted the app with no issues; the app was stapled; then Apple accepted `Amid.dmg`, which holds the stapled app, with no issues. Both tickets cover all five executables: Amid, the fixture, Sparkle, Autoupdate and Updater.
- **Distribution checks.** The stapled DMG passed `spctl --assess --type open` (`source=Notarized Developer ID`). Mounted read-only, its app passed the bundle check, staple validation, Gatekeeper (`accepted`, `source=Notarized Developer ID`) and `syspolicy_check distribution`, and matched the release app file for file.
- **Hash.** `Amid.dmg` SHA-256 `a4910ff858cdb2a5f8a64bf887b7fb69855a04b7d0a1f5d32a7741c0631e259b`.
- **Uploaded assets.** `Amid.dmg` and `SHA256SUMS` were uploaded to a draft release, downloaded again and checked with `check-release-assets.py` against the signed feed: byte-identical to the local release, stapled, and matching the feed item's length and EdDSA signature.
- **Published.** On 2026-12-03 the draft was published as the latest release, `v0.1.0-build4`, tagged at `f88f397`. Downloaded without GitHub credentials, both the release link and `releases/latest/download/Amid.dmg` returned the same bytes (SHA-256 `a4910ff8…`), and the feed `appcast.xml` went to `main`.
- **Update key.** The private EdDSA key is in the owner's login Keychain under the account `com.madeordinary.amid` and matches `SUPublicEDKey`. The Keychain trusts only `generate_keys`, which created it, so the first `sign_update` run from a checkout asks for the login password; choose Always Allow. A click on a prompt left behind by a process that has already exited changes nothing.
- **30-minute run.** The signed `91a7b91` app ran the same hidden setup as above: 339 samples, no invalid reasons, 0.677% of one core (36.0 ms per sample) and 96.3 MiB peak RSS. An RSS trace every 30 s stayed between 13 and 88 MiB and ended at 18 MiB. The host was not quiet: another project's Xcode build and two simulators were running, the 1-minute load went from 114 to 389, memory pressure reached warning and the longest gap was 10.9 s. That CPU figure measures contention, not a regression; collection code is unchanged since the 0.451% run, and Sparkle does not start until the person uses an update control. A quiet-host rerun is still owed.
- **Paired comparison with build 2.** On 2026-12-03 the signed build 2 (`2ba6a9b`, no updater) and the release build 4 app ran the same hidden setup for 180 s each, in the order build 4, build 2, build 2, build 4, on one fresh seeded 7-day store. All four runs were valid, with 33–34 samples, no unavailable samples and no gap longer than 5.5 s. Build 2 averaged 0.470% of one core (25.7 ms per sample) and build 4 averaged 0.478% (26.0 ms). The difference, 0.008 points, is smaller than the spread between two runs of the same build (0.06 points for build 2, 0.08 for build 4). Peak RSS was 96.5–97.7 MiB for build 2 and 94.8–98.3 MiB for build 4, and interrupt wakeups were 0.35–0.37 per second for both. The 1-minute load was 2–5 for the first pair and 4–40 for the second, when a simulator app and macOS storage scans started, and memory pressure stayed at warning throughout; both builds ran in each half, so the comparison holds, but these 180 s runs are not the 30-minute acceptance run. An earlier attempt at the same comparison recorded no samples for either build because the screen was locked, and Amid pauses monitoring while the screen is locked.

### In-place update on this Mac

Build 3, the same app source with only the build number changed, was installed over the owner's build 2 with its history kept. It was launched with `--update-feed` pointing at a feed served over loopback. The owner clicked through four rounds:

| Round | Served | Result |
| --- | --- | --- |
| 1 | Valid feed with its signature removed | "Couldn't check for updates"; only the feed was requested |
| 2 | Feed and archive signed with a different key | "Couldn't check for updates"; only the feed was requested |
| 3 | Amid's signed feed; one byte of `Amid.dmg` flipped | Build 4 offered; Install downloaded the image and Sparkle refused it; build 3 kept running and kept the offer |
| 4 | Amid's signed feed and the release `Amid.dmg` | Installed and relaunched as build 4 |

- **Requests.** Every request carried the user agent `Amid/0.1.0 Sparkle/2.10.1`, with no macOS version. Only the feed and, after Install, the image were requested.
- **Installed copy.** After round 4, `/Applications/Amid.app` matched the release app file for file and passed `codesign`, staple validation and Gatekeeper.
- **History continuity.** Of 1,284 history files from build 2, 1,282 were byte-identical after both replacements. The other two were the catalog and the index, which are rewritten every minute. Build 4 read the existing Keychain history key without a prompt and committed new minutes within a minute of relaunch. The remembered offer cleared itself once build 4 was running.

## Menu-bar-first build (0.1.0 build 5)

Source `74cf840` shows Amid's Dock icon only while one of its windows is open. Every titled window counts (the main window, Settings, About, Sparkle's windows and alerts) except the menu bar panel, which is marked by identity. A minimized window keeps the icon, and hiding Amid keeps whatever it had. Amid leaves the Dock only after a window closes and returns when a counted window becomes key, visible or unminimized. Launch is unchanged, and collection code is untouched.

- **Tests.** The full suite at `74cf840`: 347 run, 26 opt-in skips, 0 failures. Each of the six new rule tests fails when its rule is reverted (four single-line mutations, run in a copy of the repo).
- **First version.** It also switched to menu-bar-only during launch and on activation. That ran before SwiftUI had put the first window on screen, and the window never appeared. Leaving the Dock now waits for a window to close.
- **On the real app.** The owner clicked through a local build while the Dock state was logged from `NSRunningApplication` and the window list. Closing the last window left Amid in the menu bar; the menu bar panel alone did not bring the icon back; Open Amid and a second `open` of the app each brought back the window and the icon; minimize and hide kept the icon; closing the main window with Settings open kept it until Settings closed. The owner also checked About Amid the same way; that run was not logged.
- **Review.** Codex found three gaps, all fixed before the build: titled panels such as About and Sparkle's alerts did not count, a Sparkle progress window shown in the background never became key, and a window closed while Amid was hidden could leave the icon after unhide. It found no concurrency or benchmark issue.
- **Signing.** The same release scripts as build 4, from a clean export. Apple accepted the app and then `Amid.dmg` with no issues; both are stapled. The image and its mounted app passed Gatekeeper (`source=Notarized Developer ID`) and the pre-distribution check, and the mounted app matched the release app file for file (157 entries).
- **Hash.** `Amid.dmg` SHA-256 `da41b4891725c9a46e4953ea7c601e58b2d8214c6e50a79aa3ac45f537eef32d`.
- **Published.** The draft's assets were downloaded again and checked against the signed feed, then published on 2026-12-05 as the latest release, `v0.1.0-build5`, tagged at `74cf840`. The release link and `releases/latest/download/Amid.dmg` returned the same bytes, and the raw feed on `main` (`57e1404`) served builds 5 and 4.
- **First update through the published feed.** The owner's build 4 in `/Applications` found build 5 with Check Now and installed it with Install and Relaunch. The installed app matched the release app file for file and passed `codesign`, staple validation and Gatekeeper. Of 246 history files, 244 were byte-identical; the catalog and the index were rewritten, and a new minute was committed after the relaunch, so the Keychain history key was read.
- **Browser download.** On 2026-12-05, before this update, the owner downloaded build 4's `Amid.dmg` from the README link, replaced the installed copy and opened it; the installed app matched the published one file for file.

## Known limits

- The first 30-day History query decodes every bucket of the range (about 9 s on a full month). It runs off the main thread, but it delays the next sample.
- A locally ad-hoc signed build creates the Keychain history key with that build's code signature. A rebuilt ad-hoc binary cannot read it without a prompt, which the app suppresses. A Developer ID build keeps a stable identity across updates.
- A preference change made while Clear is running can be lost (see the declined review items above).
- Losing the update key means one manual reinstall. Amid requires a signed feed and never lets a feed failure expire, so a feed signed with a replacement key is refused. The encrypted offline backup of the key is the recovery plan.
- An `exec` of the same binary keeps cached path and project metadata until the 30-second refresh. An exec into a different binary is detected in the same sample from rusage's executable UUID. Stop re-verifies the running code independently.

## Trust fixes (0.1.0 build 6)

Source `49668ad` groups every installed version of a tool as one app, asks before a setting deletes saved history, retries failed saves and deletions, marks unsaved time as a gap, and updates Sparkle to 2.11.1. The published image comes from this commit.

- **Tests.** The full suite at `49668ad`: 390 run, 26 opt-in skips, 0 failures. The full-disk, Keychain and eight live Stop fixtures were then run separately and passed. New regression tests failed against the old behavior first.
- **Review.** Gemini Neon reviewed the plan, the app and Stop code, history storage and app identity, and asked for changes each time. Its last review, of the final storage code, approved it with two minor issues left for the next build: under a parent folder that is itself named like a version, an older version's custom name can win; and two exclusion changes that both fail to save, then only partly recover across a minute boundary, can drop up to a minute of Other and project rows.
- **Signing.** The same release scripts as build 5, from a clean export. Apple accepted the app and then `Amid.dmg`; both are stapled. The image and its mounted app passed Gatekeeper (`source=Notarized Developer ID`) and the pre-distribution check, and the mounted app matched the release app file for file (157 entries).
- **Hash.** `Amid.dmg` SHA-256 `18b27aa5c417f28441f7b57777b368b0b60e548c2ccd22b54f6882ef5dda0482`.
- **Published.** The draft's assets were downloaded again and checked against the signed feed, then published on 2026-12-24 as the latest release, `v0.1.0-build6`, tagged at `49668ad`. The release link and `releases/latest/download/Amid.dmg` returned the same bytes without GitHub credentials.
- **Not checked.** The pause icon in the real menu bar, removal of delivered notifications, MacBook lid and battery, macOS 15, a clean Mac and VoiceOver.

### CPU target missed

Two 30-minute hidden runs of the signed app on the 16 GB M1 Mac mini, now on macOS 27.3.1, with a fresh seeded 7-day store each. Both completed with no unavailable samples, no invalid reasons and a longest gap of 5.7 s. Both exceed the 0.5% CPU target and stay under 150 MiB.

| Run | Host load (1 min) | Samples | CPU (% of one core) | CPU per sample | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: |
| 1 | median 12, up to 379: another project's simulator and Xcode build | 339 | 0.610 | 32.4 ms | 84.7 MiB |
| 2 | median 1.7; rose in the last two minutes | 348 | 0.663 | 34.3 ms | 119.6 MiB |

In run 2 every two-minute interval after startup was between 0.61% and 0.71%, so other work does not explain the miss.

The signed builds 4, 5 and 6 then ran at the same time, so each saw the same load, clock speed and processes: three rounds of 120 s after a 30 s warmup, with the launch order rotated.

| Round | Build 4 | Build 5 | Build 6 |
| --- | ---: | ---: | ---: |
| 1 | 0.633 | 0.618 | 0.641 |
| 2 | 0.477 | 0.469 | 0.486 |
| 3 | 0.536 | 0.500 | 0.489 |
| Mean | 0.549 | 0.529 | 0.539 |

- **Not a build 6 regression.** The builds differ by far less than the rounds do. Instructions agree: 15.3, 14.5 and 15.6 million per second.
- **Cause unknown.** Build 4 averaged 0.478% in 180 s runs on 2026-12-03. The mini was updated to macOS 27.3.1 on 2026-12-22. In one short build 6 run on a quiet host the processor averaged 1.4 GHz, against about 2.2 GHz under load, so the same work took more CPU time. Neither is shown to explain the change.
- **Published anyway.** The owner approved publishing with the miss disclosed, because build 5 uses as much and build 6 fixes how history and exclusions are kept.

## Agents and keep awake (0.1.0 build 7)

Source `6d6ae0d` adds the Agents screen, what ended agents left running, the largest memory holders, keep awake with an end time, and CPU of commands that finish between samples. The published image comes from `1b19541`, which adds only the version number and these notes.

- **Tests.** The full suite at `6d6ae0d`: 465 run, 26 opt-in skips, 0 failures. The full-disk, Keychain and eight live Stop fixtures were run separately and passed. The review's fixes were broken one at a time in a separate copy, 36 breaks in all; 35 made at least one test fail. The other, the order in which an overlapping lock and unlock clear and measure, depends on timing no test could force.
- **Review.** Gemini Neon reviewed the counting code and the agent, keep awake and app code three times. Its third review approved the counting code. On the rest it asked for changes, five in all: what a quick unlock left on screen, alerts kept by a lock while turning history off was being saved, a notification naming an app just excluded, a late change to history off during a pause, and keep awake ending early after a clock was corrected. `6d6ae0d` fixes them; Neon has not seen those fixes. A process ID reused while a sample is taken has no test because it could not be reproduced.
- **Signing.** The same release scripts as build 6, from a clean export. Apple accepted the app and then `Amid.dmg`; both are stapled. The image and its mounted app passed Gatekeeper (`source=Notarized Developer ID`) and the pre-distribution check, and the mounted app matched the release app file for file (157 entries). The signed app opened and quit in a verification launch.
- **Hash.** `Amid.dmg` SHA-256 `948b11f54741599ecd1bddc07500f5e91d51231b4d795640ba395b081825c708`.
- **Published.** The draft's assets were downloaded again and checked against the signed feed, then published on 2026-12-25 as the latest release, `v0.1.0-build7`, tagged at `1b19541`. The release link and `releases/latest/download/Amid.dmg` returned the same bytes without GitHub credentials.
- **Keep awake.** In the packaged app macOS listed the hold after it was turned on, and no longer listed it after it was turned off, after quitting and after a forced kill.
- **Agents.** Nine live agents were listed separately on the 16 GB M1 Mac mini.
- **Not checked.** Updating an installed build 5 or 6 through the published feed; the panel opened from the real menu bar, where this Mac currently lists no third-party items; MacBook lid, battery and heat; a full overnight session; macOS 15; a clean Mac; VoiceOver.

### CPU target met

One 30-minute hidden run of the ad-hoc signed `7204f2d` beside build 6 on the 16 GB M1 Mac mini, macOS 27.3.1, with a fresh seeded 7-day store each. Both saw the same load (1.4 to 2.7), clock speed (about 1.2 GHz) and processes (484 at the end). Both completed with no unavailable samples, no invalid reasons and a longest gap of 5.5 s.

| Build | Samples | CPU (% of one core) | CPU per sample | Instructions per second | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| 7 candidate | 351 | 0.469 | 24.1 ms | 7.8 million | 101.5 MiB |
| 6 | 349 | 0.644 | 33.3 ms | 11.6 million | 124.6 MiB |

- **Little room.** The target is 0.5%. CPU use rises with the number of processes, and one of two 60 s runs of a slightly earlier build measured 0.580%.
- **Later fixes.** `6d6ae0d` changes locking, sleep, exclusions and keep awake, not how a sample is taken. In one 60 s run it measured 0.344% beside 0.435% for `7204f2d` and 0.541% for build 6. The 30-minute run was not repeated.
- **Not the reference Mac.** The release gate names an M1 Air with 8 GB and about 1,000 processes, which was not available.

## Fixes and agents first (0.1.0 build 8)

Source `9661d34` fixes two bugs that could lose data, both present in builds 4 to 7: Clear History could delete names, exclusions and other settings when the history could not be opened, and including an excluded project again deleted saved history of other apps. It also puts agents first on Overview and in the menu bar panel, gives Agents a list with details beside it, and marks agents that have barely used the CPU. The published image comes from `8d63644`, which adds only the version number.

- **Tests.** The full suite at `8d63644`: 530 run, 26 opt-in skips, 0 failures. The full-disk, Keychain and eight live Stop fixtures were run separately at `9661d34` and passed.
- **Audit.** A GPT-6.3 Astra audit of build 7 found both data-loss bugs. The tagged source of builds 4 to 7 contains both.
- **Review.** Gemini Neon reviewed the changes since build 7 three times and asked for changes each time. The third review confirmed five of the six fixes it was sent and raised five problems: a settings change that quitting might not ask about, a late interruption undoing an alert's recovery, "Resuming" staying on screen after Clear, sleep or lock, a message shown during Clear, and the last reading's time being forgotten a step late. `9661d34` changes all five; Neon has not seen those changes.
- **Broken on purpose.** Six breaks of the third round's fixes each made at least one test fail. A seventh, asking the store about the last settings change in two steps instead of one, did not: as compiled, nothing can run between the two steps, so the loss Neon described could not be produced. The change stays as a safeguard without a test of its own.
- **Signing.** The same release scripts as build 7, from a clean export. Apple accepted the app and then `Amid.dmg`; both are stapled. The image and its mounted app passed Gatekeeper (`source=Notarized Developer ID`) and the pre-distribution check, and the mounted app matched the release app file for file (157 entries). The signed app opened and quit in a verification launch.
- **Hash.** `Amid.dmg` SHA-256 `a799f405afbe62bd70142ed46c653c05c2fafbdf3099b9745ba721c613c7e5af`.
- **Published.** The draft's assets were downloaded again and checked against the signed feed, then published on 2026-12-26 as the latest release, `v0.1.0-build8`, tagged at `8d63644`. The release link and `releases/latest/download/Amid.dmg` returned the same bytes without GitHub credentials.
- **Agents.** At `db57c6c`, before the third round's fixes, nine live agents were listed with their projects on the 16 GB M1 Mac mini, idle ones were marked quiet, and pausing and resuming was followed in the packaged app. That was not repeated on the final code.
- **Not checked.** Updating an installed build through the published feed to build 8; MacBook lid, battery and heat; a full overnight session; macOS 15; an 8 GB Mac; a clean Mac; VoiceOver.

### CPU target met by build 8

One 30-minute hidden run of the ad-hoc signed `9661d34` beside build 7's code (`1b19541`, ad-hoc signed) on the 16 GB M1 Mac mini, macOS 27.3.1, with the same seeded 7-day history. Both saw the same load (2.5 at the start, 4.7 at the end), clock speed (1.51 GHz) and processes (833 at the end). Both completed with no unavailable samples, no invalid reasons and a longest gap of 5.8 s.

| Build | Samples | CPU (% of one core) | CPU per sample | Instructions per second | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| 8 | 339 | 0.414 | 22.0 ms | 9.2 million | 80.5 MiB |
| 7 | 339 | 0.417 | 22.2 ms | 9.2 million | 80.9 MiB |

- **No heavier than build 7.** The two differ by less than 1%.
- **Runs that do not count.** An earlier 30-minute run of `db57c6c` ended after about 6.5 minutes when both test copies were asked to quit. Up to then build 8 had used 0.643% and build 7 0.538%, with about 900 processes. A 180 s run of `9661d34` on a heavily loaded host measured 0.438% beside 0.434%, with collection gaps over 15 s.
- **Not the reference Mac.** The release gate names an M1 Air with 8 GB and about 1,000 processes, which was not available.

## Left running, ports and keep awake (0.1.0 build 9)

Source `7c0e21b` shows what ended agents left running, lets a person stop a Node.js or Python server that an ended agent left, copies a cleanup list for an agent, groups projects and ports by who started them, and gives keep awake more lengths, no end time and a choice for the display. It fixes agents that disappeared when Claude Code updated itself, and history deleted under a wrong date. The published image comes from `b22c359`, which adds only the version number.

- **Tests.** The full suite at `b22c359`: 590 run, 27 opt-in skips, 0 failures. The full-disk, Keychain and nine live Stop fixtures were run separately at `7c0e21b` and passed.
- **Review.** Gemini Neon reviewed the changes since build 8 three times and asked for changes each time. The third review raised 13 points about the second round's fixes. The most important: a date corrected while a sample was being taken could still delete saved history, a confirmation could outlive a pause when two reviews were open, a Stop interrupted by a lock was not recorded, and a server could be offered for Stop while an unreadable agent that started it was still running. `7c0e21b` changes 12 of them and most of the last; Neon has not seen those changes.
- **Left as it is.** When the Mac's clock is set back and Amid is opened again within the hour, one notification can come early or late.
- **Broken on purpose.** Undoing 13, 11 and 12 pieces of the three rounds' fixes in a separate copy made at least one test fail each time. Four small fixes of the first round have no test of their own.
- **Real app.** In the packaged `7c0e21b`, pausing closed an open Stop review and nothing was stopped. A confirmed Stop of Amid's own test server sent one signal, the server exited, and the result stayed on screen through a pause. Before the reviews, in an earlier package of this branch, a stand-in agent's server was listed as left running ten minutes after the agent ended.
- **Signing.** The same release scripts as build 8, from a clean export. Apple accepted the app and then `Amid.dmg`; both are stapled. The image and its mounted app passed Gatekeeper (`source=Notarized Developer ID`) and the pre-distribution check, and the mounted app matched the release app file for file (157 entries). The signed app opened and quit in a verification launch.
- **Hash.** `Amid.dmg` SHA-256 `013e9863678e105721bea63f04d114fdc55146f27652cbfc1ce3e5a80ac9e0be`.
- **Published.** The draft's assets were downloaded again and checked against the signed feed, then published on 2026-12-27 as the latest release, `v0.1.0-build9`, tagged at `b22c359`. The release link and `releases/latest/download/Amid.dmg` returned the same bytes without GitHub credentials.
- **Not checked.** Updating an installed build through the published feed to build 9; MacBook lid, battery and heat; a full overnight session; macOS 15; an 8 GB Mac; a clean Mac; VoiceOver.

### CPU target met by build 9

One 30-minute hidden run of the ad-hoc signed `7c0e21b` beside build 8's code on the 16 GB M1 Mac mini, macOS 27.3.1, with the same seeded 7-day history. Both saw the same load (1.46 at the start, 1.19 at the end), clock speed (1.15 GHz) and processes (579 at the end). Both completed with no unavailable samples and a longest gap of 5.54 s.

| Build | Samples | CPU (% of one core) | CPU per sample | Instructions per second | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| 9 | 345 | 0.413 | 21.5 ms | 6.98 million | 95.6 MiB |
| 8 | 346 | 0.413 | 21.5 ms | 6.88 million | 95.3 MiB |

- **Before the last fixes.** A 30-minute run of `0705a59`, just before the third review, measured 0.352% beside 0.340% for build 8, with 98.3 MiB for both and about 600 processes.
- **Not the reference Mac.** The release gate names an M1 Air with 8 GB and about 1,000 processes, which was not available.

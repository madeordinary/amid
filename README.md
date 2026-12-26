# Amid, by Made Ordinary

<p align="center">
  A quiet activity monitor for the Mac menu bar. See which apps, development projects and local servers are using your CPU, memory and ports.<br>
  Everything is measured and kept on your Mac. No account, no analytics, and no network requests unless you ask for updates.
</p>

<p align="center">
  <a href="https://github.com/madeordinary/amid/releases"><strong>Releases</strong></a>
  · Apple silicon · macOS 15 or later · Free and open source (MIT)
</p>

**Development preview.** Builds are signed with Developer ID and notarized by Apple. Testing on macOS 15, on an 8 GB Mac and in a two-week beta is still open; see [release gates](docs/release-gates.md).

## What it does

- **Menu bar panel.** CPU, memory used, swap, free space on the startup disk and the memory pressure macOS reports, with your busiest coding agents (or apps, when no agent is running) and what holds the most memory. One click opens the full window.
- **Coding agents.** One row for each running Claude Code, Codex, Antigravity, GitHub Copilot or opencode, with its project, running time, CPU, memory, ports and everything it started. An agent that has barely used the CPU for five minutes or more is marked **quiet**; Amid can't tell whether it is waiting for you, finished or thinking. **Left running** lists what is still there ten minutes after an agent ended, such as a server on port 3000. Open it, keep it, or stop it if it is a Node.js or Python server; **List for your AI** copies a text you can paste into any agent, saying what was left behind and what must stay. Amid recognizes an agent by its program file and never reads prompts or commands, so an agent that runs inside Node.js, such as Gemini CLI, shows as Node.js. It can't tell whether an agent is waiting for you.
- **Keep awake.** Stops the Mac from sleeping while idle, from 30 minutes to 8 hours, until a time you pick, or until you turn it off. It stops early at a battery level you choose (20% to start) or if the Mac gets too hot. The display can still turn off, unless you keep it on too. Choosing Sleep, or closing a MacBook's lid so that it sleeps, ends it.
- **Applications.** Processes grouped into the apps they belong to, with CPU and memory. CPU is shown as a share of your whole Mac (all cores together are 100%) and as cores in use (one fully busy core is 1.00).
- **Projects.** Node.js, Python and other development processes grouped by the project folder they run in, found from their working directory and project files such as `package.json`. Amid checks whether those files exist; it never opens them. Each project shows the agents working in it, its servers and what was left running, and you can add a folder yourself.
- **Ports.** Listening TCP ports by project, with the process that owns each one, the agent that started it, and whether other devices may reach it. Amid sees the sockets macOS lets it read without admin rights, so a port owned by another user or a protected process can appear without an owner or not at all. It never scans, connects or reads traffic.
- **History, if you want it.** Choose Off, 24 hours, 7 days or 30 days when you start. Off keeps only the last 15 minutes in memory. Kept history is encrypted on this Mac, and a text table sits beside every chart. Monitoring stops while the Mac sleeps or the screen is locked. That time, and time when Amid isn't running, is shown as a gap, not filled in.
- **Alerts.** Sustained CPU, growing memory or swap, memory pressure, a nearly full startup disk, and servers that have sat idle. Notifications stay off until you turn them on.
- **Stop a development server.** For a Node.js or Python server you declare as your own, Amid can send one graceful stop signal after checking it is still the exact process you reviewed. It never force-quits, and other apps stay read-only. See [action safety](docs/action-safety.md).

## Privacy

- Amid never reads command arguments, environment variables, source files, the clipboard, passwords or network traffic.
- No account, analytics, telemetry or crash uploads. No admin helper and no Full Disk Access.
- History, preferences and names you give to apps are encrypted with a key kept in your Keychain. If the key or the data is unreadable, Amid shows that rather than falling back to unencrypted storage. **Clear History** removes recorded activity and keeps your preferences.
- **Network:** Amid makes no network requests until you turn on weekly update checks or click **Check Now**. A check downloads Amid's signed update feed from `raw.githubusercontent.com`, which sends your IP address and the Amid and Sparkle versions, never history, processes or projects. **Install Update…** downloads the update from GitHub (`github.com` and its release-asset servers) only after you click.
- **Diagnostics** shows you the exact file before you save it, and saves it only to your Mac. Amid has no upload.

## Install

1. Download **[Amid.dmg](https://github.com/madeordinary/amid/releases/latest/download/Amid.dmg)**, the newest build on [Releases](https://github.com/madeordinary/amid/releases).
2. Open the DMG and drag **Amid** onto the **Applications** folder.
3. Open Amid from Applications. It appears in the menu bar and asks how much history to keep. Nothing is measured until you choose.

To update by hand, quit Amid, then drag the new copy over the one in Applications. History and preferences are stored separately and stay.

## Updates

Updates are off until you choose them, during setup or in Settings:

- **Check for updates weekly** looks at most once a week, and never while monitoring is paused or the screen is locked.
- **Check Now** looks right away. When a newer build is found, Settings and the menu panel show it with an install button, and it stays offered after a restart until you install or skip it.
- **Install Update…** downloads the update, checks its signature against Amid's update key, and asks before restarting Amid. If you are clearing history or stopping a server, the restart waits until that finishes.

Preview builds receive preview releases.

## Using Amid

- **Command-1** to **Command-8** switch between Overview, Agents, Applications, Projects, Ports, History, Alerts and Settings.
- **Command-F** searches Agents, Applications, Projects and Ports.
- **Command-R** refreshes now; **Command-Shift-P** pauses or resumes monitoring.
- Rename or exclude an app or project from its inspector. Add a project folder in Settings when Amid groups a project inside another one too broadly.
- Closing the window keeps Amid in the menu bar, and its Dock icon goes away until you open a window again. **Quit** in the menu panel exits.

## Build from source

You need an Apple silicon Mac with Xcode 27 (Swift 6.4). The first build downloads Sparkle 2.11.1, Amid's only third-party runtime component, pinned by checksum in [Package.swift](Package.swift).

```sh
git clone https://github.com/madeordinary/amid.git
cd amid
bash scripts/build.sh
bash scripts/test.sh
bash scripts/package.sh
open build/Amid.app
```

`package.sh` makes a local build with an ad-hoc signature, which is not notarized. To try Amid without touching your real history, open it in verification mode, which uses temporary storage and a throwaway key:

```sh
open -n build/Amid.app --args --verification
```

To try the graceful stop safely, `bash scripts/start-demo-server.sh` starts a small test server that exits on its own after five minutes. Find **AmidFixture** in Ports and review its stop preview.

## Project documents

- [Product requirements](PRD.md) and the [requirement-to-evidence matrix](docs/requirements.md)
- [Release gates](docs/release-gates.md), [beta plan](docs/beta-plan.md) and [what remains](docs/handoff.md#what-remains)
- [December 2026 refresh evidence](docs/evidence/refresh-2026-12.md): the signed builds, their checks, and the 30-minute CPU and memory runs
- [Update checks and installs](docs/updater-plan.md)
- [Storage design](docs/storage-design.md), [collectors](docs/phase0-collectors.md) and [action safety](docs/action-safety.md)
- [Dependencies and licenses](docs/dependencies.md) and [localization](docs/localization.md)

## License

Amid is MIT licensed; see [LICENSE](LICENSE). Sparkle is MIT licensed, and its license and notices ship inside the app. The Serel Memory and Serel Kit workflow tools used during development are MIT licensed, are not part of the app, and their notices are in [LICENSES](LICENSES).

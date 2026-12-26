import SwiftUI
import AppKit
import AmidCore

@main
struct AmidApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel
    init() {
        // Bundles without Amid's feed and key (`swift run`, test hosts) have no updater and make no update requests.
        var updates: (@MainActor () -> (any UpdateService)?)?
        if SparkleUpdateService.isConfigured() { updates = { SparkleUpdateService() } }
        let model = AppModel(updateService: updates, notifier: SystemAlertNotifier.isSupported() ? SystemAlertNotifier() : nil)
        _model = State(initialValue: model)
        // The delegate starts monitoring at launch and flushes history at quit, with or without a window or panel.
        AppDelegate.launchModel = model
    }
    var body: some Scene {
        // One window: a second would share this model's selection, and closing either would stop the other's updates.
        Window("Amid", id: "main") {
            MainWindow(model: model)
                .preferredColorScheme(model.verificationColorScheme)
                .frame(minWidth: 960, minHeight: 640)
                .task { await model.start() }
        }
        .defaultSize(width: 1180, height: 780)
        .defaultLaunchBehavior(.presented)
        .commands { AmidCommands(model: model) }
        MenuBarExtra {
            MenuPanel(model: model).preferredColorScheme(model.verificationColorScheme).task { await model.start() }
                .background(MenuBarPanelMarker { if model.menuPanelVisible != $0 { model.menuPanelVisible = $0 } })
        } label: {
            Label(model.menuTitle, systemImage: model.menuSymbol)
                .accessibilityLabel("Amid")
                .accessibilityValue(model.menuAccessibilityValue)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Every command that names a screen also brings the window that shows it, which may be closed, minimized or behind others.
/// Settings is one of those screens, not a second window that would hide which of the two a command changed.
struct AmidCommands: Commands {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    private func show(_ destination: Destination) { model.destination = destination; DockPresenceController.showMainWindow(openWindow) }
    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .appSettings) { Button("Settings…") { show(.settings) }.keyboardShortcut(",", modifiers: .command) }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find") { show(model.destination); model.requestSearch() }.keyboardShortcut("f", modifiers: .command).disabled(!model.destination.hasSearch)
        }
        CommandMenu("Monitor") {
            Button(model.paused ? localized("Resume Monitoring") : localized("Pause Monitoring")) { model.togglePause() }
                .keyboardShortcut("p", modifiers: [.command, .shift]).disabled(model.settingsLocked)
            Button("Refresh Now") { Task { await model.refreshNow() } }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
            ForEach(Destination.allCases) { destination in
                Button(destination.title) { show(destination) }
                    .keyboardShortcut(destination.shortcut, modifiers: .command)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var launchModel: AppModel?
    var model: AppModel? { Self.launchModel }
    private let dockPresence = DockPresenceController()
    private var lease: HistoryLease?
    /// Another copy of Amid already uses this history: that one opens its window, and this one quits before it reads anything.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let model, !model.isVerification else { return }
        switch HistoryLease.claim(in: AppModel.historyDirectory) {
        case .held(let lease): self.lease = lease
        // Without a lock file Amid runs as it always has; the store reports what is wrong with its folder.
        case .unavailable: break
        case .taken:
            model.standDown()
            let own = ProcessInfo.processInfo.processIdentifier
            let other = Bundle.main.bundleIdentifier.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first { $0.processIdentifier != own } }
            guard let url = other?.bundleURL else { exit(0) }
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in exit(0) }
        }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // The Dock icon follows Amid's windows; the menu bar item is always there.
        dockPresence.start()
        // start() is idempotent; views may also call it. Onboarding consent still gates every sample.
        guard let model else { return }
        Task { await model.start() }
    }
    private var terminating = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A second Quit (or an update restart) while the first is still saving waits for that one's reply.
        guard !terminating else { return .terminateLater }
        terminating = true
        // Logging out, restarting and shutting down can't wait for an answer.
        let asks = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) == nil
        Task {
            while asks, let model, await model.settingsUnsaved() {
                switch unsavedSettingsAlert().runModal() {
                case .alertFirstButtonReturn: continue
                case .alertSecondButtonReturn: terminating = false; sender.reply(toApplicationShouldTerminate: false); return
                default: break
                }
                break
            }
            await model?.prepareToQuit(); sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    private func unsavedSettingsAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localized("Your latest settings aren't saved yet")
        alert.informativeText = localized("Amid can't write to its encrypted history right now. If you quit, your previous settings come back next time, along with any history the new ones deleted. Check free disk space and that your login Keychain is unlocked.")
        for title in [localized("Try Again"), localized("Cancel"), localized("Quit Anyway")] { alert.addButton(withTitle: title) }
        return alert
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

enum Destination: String, CaseIterable, Identifiable {
    case overview = "Overview", agents = "Agents", applications = "Applications", projects = "Projects", ports = "Ports"
    case history = "History", alerts = "Alerts", settings = "Settings"
    var id: String { rawValue }
    var title: String { localized(rawValue) }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .agents: "sparkles"
        case .applications: "app.dashed"
        case .projects: "folder"
        case .ports: "network"
        case .history: "clock.arrow.circlepath"
        case .alerts: "bell"
        case .settings: "slider.horizontal.3"
        }
    }
    var hasSearch: Bool { [.agents, .applications, .projects, .ports].contains(self) }
    var shortcut: KeyEquivalent { KeyEquivalent(Character(String(Self.allCases.firstIndex(of: self)! + 1))) }
    var subtitle: String {
        let key: String = switch self {
        case .overview: "What your agents and your Mac are doing right now."
        case .agents: "Each running agent and everything it started."
        case .applications: "Every program Amid can read, grouped by app."
        case .projects: "What runs in each of your project folders."
        case .ports: "Open ports on this Mac and the process behind each one."
        case .history: "What was measured, with breaks where nothing was."
        case .alerts: "Sustained changes worth a closer look."
        case .settings: "Your data, your defaults."
        }
        return localized(key)
    }
}

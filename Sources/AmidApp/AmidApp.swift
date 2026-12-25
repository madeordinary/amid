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
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Monitor") {
                Button(model.paused ? localized("Resume Monitoring") : localized("Pause Monitoring")) { model.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift]).disabled(model.settingsLoading)
                Button("Refresh Now") { Task { await model.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                Divider()
                ForEach(Destination.allCases) { destination in
                    Button(destination.title) { model.destination = destination }
                        .keyboardShortcut(destination.shortcut, modifiers: .command)
                }
            }
        }
        MenuBarExtra {
            MenuPanel(model: model).preferredColorScheme(model.verificationColorScheme).task { await model.start() }
                .background(MenuBarPanelMarker { if model.menuPanelVisible != $0 { model.menuPanelVisible = $0 } })
        } label: {
            Label(model.menuTitle, systemImage: model.menuSymbol)
                .accessibilityLabel("Amid")
                .accessibilityValue(model.menuAccessibilityValue)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsScreen(model: model).preferredColorScheme(model.verificationColorScheme).frame(width: 740, height: 670) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var launchModel: AppModel?
    var model: AppModel? { Self.launchModel }
    private let dockPresence = DockPresenceController()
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
        Task { await model?.prepareToQuit(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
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
    var shortcut: KeyEquivalent { KeyEquivalent(Character(String(Self.allCases.firstIndex(of: self)! + 1))) }
    var subtitle: String {
        let key: String = switch self {
        case .overview: "A clear view of what your Mac is doing."
        case .agents: "Each running agent and everything it started."
        case .applications: "Observed processes, grouped by their application evidence."
        case .projects: "Native workloads connected to accessible project roots."
        case .ports: "Listening TCP endpoints and the processes that own them."
        case .history: "Measured activity, with coverage and gaps kept visible."
        case .alerts: "Sustained changes worth a closer look."
        case .settings: "Your data, your defaults."
        }
        return localized(key)
    }
}

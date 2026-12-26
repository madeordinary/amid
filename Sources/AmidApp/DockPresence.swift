import SwiftUI
import AppKit

/// Amid lives in the menu bar and shows a Dock icon only while one of its windows is open. Every titled window counts
/// (the main window, About, Sparkle's windows and alerts) except the menu bar panel; a minimized window keeps
/// the icon so it can be restored, and while Amid is hidden (Command-H) it keeps the icon it had.
enum DockPresence {
    struct WindowState: Equatable {
        var titled: Bool
        var menuBarPanel: Bool
        var visible: Bool
        var miniaturized: Bool
    }

    static func counts(_ window: WindowState) -> Bool { window.titled && !window.menuBarPanel }

    /// Whether Amid should show a Dock icon, or nil to keep the current one.
    static func showsDockIcon(windows: [WindowState], appHidden: Bool) -> Bool? {
        // A hidden app's windows report not visible; keep the icon so a hidden window can be brought back.
        if appHidden { return nil }
        return windows.contains { counts($0) && ($0.visible || $0.miniaturized) }
    }
}

extension DockPresence.WindowState {
    @MainActor init(_ window: NSWindow) {
        self.init(titled: window.styleMask.contains(.titled), menuBarPanel: DockPresenceController.menuBarPanels.contains(window),
                  visible: window.isVisible, miniaturized: window.isMiniaturized)
    }
}

/// Applies `DockPresence`. Amid leaves the Dock only after one of its windows closes, never at launch or activation,
/// when SwiftUI may not have put the first window on screen yet (leaving then kept that window from ever appearing).
/// It returns whenever a counted window becomes key, visible or unminimized, including one shown in the background.
@MainActor
final class DockPresenceController {
    /// The menu bar panel's window, marked by `MenuBarPanelMarker`.
    static let menuBarPanels = NSHashTable<NSWindow>.weakObjects()
    private var observers: [NSObjectProtocol] = []
    /// A window closed while Amid was hidden; look again once it is unhidden.
    private var closedWhileHidden = false

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            // Delivered on the main queue, so the window can be read there.
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let window = object as? NSWindow, DockPresence.counts(.init(window)) else { return }
                // The closing window is still on screen when willClose arrives, so look once it has gone.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.update() } }
            }
        })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                nonisolated(unsafe) let object = note.object
                MainActor.assumeIsolated {
                    guard let window = object as? NSWindow, window.isVisible, DockPresence.counts(.init(window)) else { return }
                    Self.showForWindow()
                }
            })
        }
        observers.append(center.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.closedWhileHidden else { return }
                self.closedWhileHidden = false
                DispatchQueue.main.async { MainActor.assumeIsolated { self.update() } }
            }
        })
    }

    private func update() {
        let app = NSApplication.shared
        guard let shows = DockPresence.showsDockIcon(windows: app.windows.map(DockPresence.WindowState.init), appHidden: app.isHidden)
        else { closedWhileHidden = true; return }
        let policy: NSApplication.ActivationPolicy = shows ? .regular : .accessory
        if app.activationPolicy() != policy { app.setActivationPolicy(policy) }
    }

    /// Brings the main window to the front, wherever it was.
    static func showMainWindow(_ openWindow: OpenWindowAction) {
        showForWindow()
        openWindow(id: "main")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    /// Called when an Amid window opens or comes back, and just before the menu bar panel opens the window, so the
    /// window arrives with its Dock icon and menus.
    static func showForWindow() {
        let app = NSApplication.shared
        guard app.activationPolicy() != .regular else { return }
        let wasActive = app.isActive
        app.setActivationPolicy(.regular)
        // Reopened from Finder, Spotlight or Launchpad, Amid is active before its window opens, and macOS leaves the menu
        // bar with the app before it. It hands it over only when another app becomes active in between; activating
        // Amid again, or deactivating it first, changes nothing.
        guard wasActive else { return }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.activate()
        DispatchQueue.main.async { app.activate(ignoringOtherApps: true) }
    }
}

/// Marks the window that hosts the menu bar panel, so it never counts as an open Amid window, and says when it closes and
/// reopens: SwiftUI keeps a closed panel, and would redraw it with every sample.
struct MenuBarPanelMarker: NSViewRepresentable {
    var shown: @MainActor (Bool) -> Void
    func makeNSView(context: Context) -> MarkerView { MarkerView(shown: shown) }
    func updateNSView(_ view: MarkerView, context: Context) { view.shown = shown }

    @MainActor final class MarkerView: NSView {
        var shown: @MainActor (Bool) -> Void
        private var visibility: NSKeyValueObservation?
        init(shown: @escaping @MainActor (Bool) -> Void) { self.shown = shown; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("Programmatic view only") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visibility = nil
            guard let window else { return }
            DockPresenceController.menuBarPanels.add(window)
            if window.isVisible { shown(true) }
            // Said the moment it opens, so its content is there before it is drawn. AppKit changes windows on the main thread.
            visibility = window.observe(\.isVisible) { [weak self] window, _ in
                MainActor.assumeIsolated { self?.shown(window.isVisible) }
            }
        }
    }
}

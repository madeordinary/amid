import XCTest
@testable import AmidApp

final class DockPresenceTests: XCTestCase {
    private func window(titled: Bool = true, menuBarPanel: Bool = false, visible: Bool = false, miniaturized: Bool = false) -> DockPresence.WindowState {
        DockPresence.WindowState(titled: titled, menuBarPanel: menuBarPanel, visible: visible, miniaturized: miniaturized)
    }

    func testOpenWindowShowsTheDockIcon() {
        XCTAssertEqual(DockPresence.showsDockIcon(windows: [window(visible: true)], appHidden: false), true)
    }

    func testMinimizedWindowKeepsTheDockIcon() {
        XCTAssertEqual(DockPresence.showsDockIcon(windows: [window(miniaturized: true)], appHidden: false), true)
    }

    func testClosedWindowsHideTheDockIcon() {
        XCTAssertEqual(DockPresence.showsDockIcon(windows: [], appHidden: false), false)
        XCTAssertEqual(DockPresence.showsDockIcon(windows: [window(), window()], appHidden: false), false)
    }

    func testMenuBarPanelAndStatusItemDoNotCount() {
        let panel = window(menuBarPanel: true, visible: true)
        let statusItem = window(titled: false, visible: true)
        XCTAssertFalse(DockPresence.counts(panel))
        XCTAssertFalse(DockPresence.counts(statusItem))
        XCTAssertEqual(DockPresence.showsDockIcon(windows: [panel, statusItem], appHidden: false), false)
    }

    func testAnyOpenWindowCounts() {
        // The main window closed while Settings, About, or a Sparkle window or alert (titled panels included) stays open.
        XCTAssertTrue(DockPresence.counts(window()))
        XCTAssertEqual(DockPresence.showsDockIcon(windows: [window(), window(visible: true), window(menuBarPanel: true, visible: true)],
                                                  appHidden: false), true)
    }

    func testHiddenAppKeepsWhateverItHad() {
        XCTAssertNil(DockPresence.showsDockIcon(windows: [window()], appHidden: true))
        XCTAssertNil(DockPresence.showsDockIcon(windows: [], appHidden: true))
    }
}

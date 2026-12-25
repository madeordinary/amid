import XCTest
import SwiftUI
@testable import AmidCore
@testable import AmidApp

@MainActor
final class AgentsScreenTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private func process(_ pid: Int32, parent: Int32 = 1, name: String = "node", runtime: String? = nil, project: String? = nil, ports: [UInt16] = [], cpu: Double? = 10) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "fixture", pid: pid, uid: 501, startSeconds: 1000 + UInt64(pid), startMicroseconds: 0), parentPID: parent,
                      executable: "/fixture/\(name)", name: name, runtime: runtime, cpuPercent: cpu, memoryBytes: 200 << 20, memoryMethod: .footprint,
                      projectPath: project, applicationID: "executable:/fixture/\(name)", applicationName: name, groupingReason: "fixture",
                      endpoints: ports.map { Endpoint(address: "127.0.0.1", port: $0, family: "IPv4", scope: "Loopback") }, portAvailability: .available, observedSince: base)
    }
    private func leftover(_ processes: [ProcessSample], seen: TimeInterval = 0, ended: TimeInterval = 5) -> AgentLeftover {
        AgentLeftover(sessionID: "s", tool: .claudeCode, projectPath: "/work/shop", lastSeen: base.addingTimeInterval(seen), endedBy: base.addingTimeInterval(ended), processes: processes)
    }
    private func activity(_ leftovers: [AgentLeftover]) -> AgentActivity { var activity = AgentActivity(); activity.leftovers = leftovers; return activity }
    private final class Hold: PowerAssertionHolding { func hold(for seconds: TimeInterval) -> PowerHoldResult { .held }; func release() {} }
    private func model(battery: Bool = true) -> AppModel {
        let reading = PowerReading(onBattery: false, batteryPercent: battery ? 80 : nil, heat: .nominal, hasBattery: battery)
        return AppModel(arguments: ["Amid"], keepAwake: KeepAwakeController(holder: Hold(), reading: { reading }))
    }

    func testDurationsUseTwoUnitsAndNeverSeconds() {
        XCTAssertEqual(durationText(59), "under 1 min"); XCTAssertEqual(durationText(-5), "under 1 min")
        XCTAssertEqual(durationText(60), "1 min"); XCTAssertEqual(durationText(119), "1 min", "Never rounded up")
        XCTAssertEqual(durationText(3 * 3600 + 12 * 60), "3 hr, 12 min"); XCTAssertEqual(durationText(26 * 3600 + 59), "1 day, 2 hr")
    }
    func testLeftoversSayWhatWhoAndWhen() {
        XCTAssertEqual(leftoverTitle(leftover([process(1, ports: [4000])])), "node on port 4000")
        XCTAssertEqual(leftoverTitle(leftover([process(1, name: "sh"), process(2, ports: [5173, 4000, 4000]), process(3)])), "node and 2 more on port 4000 · 5173")
        XCTAssertEqual(leftoverTitle(leftover([process(1, name: "watchman")])), "watchman"); XCTAssertEqual(leftoverTitle(leftover([])), "")
        let now = base.addingTimeInterval(20 * 60), ended = momentText(base.addingTimeInterval(5), now: now)
        XCTAssertEqual(leftoverOrigin(leftover([]), project: "shop", now: now), "Started by Claude Code in shop, which ended \(ended).")
        XCTAssertEqual(leftoverOrigin(leftover([]), project: nil, now: now), "Started by Claude Code, which ended \(ended).")
        // Amid was not watching for an hour, so it does not claim to know when.
        let unsure = leftover([], seen: 0, ended: 3600), later = base.addingTimeInterval(3700)
        XCTAssertEqual(leftoverOrigin(unsure, project: "shop", now: later), "Started by Claude Code in shop, which ended between \(clockText(base, now: later)) and \(clockText(base.addingTimeInterval(3600), now: later)).")
        XCTAssertNotEqual(clockText(base, now: base.addingTimeInterval(3 * 86400)), clockText(base, now: base), "Another day is named")
        XCTAssertTrue(momentText(base, now: base).hasPrefix("at ")); XCTAssertTrue(momentText(base, now: base.addingTimeInterval(3 * 86400)).hasPrefix("on "))
    }
    func testADismissedLeftoverStaysHiddenAndOthersStay() {
        let model = model(); XCTAssertTrue(model.leftovers.isEmpty); model.dismissLeftover("s")
        model.showAgentsForTesting(activity([leftover([process(1)])])); XCTAssertTrue(model.leftovers.isEmpty)
        model.showAgentsForTesting(activity([leftover([process(1)]), AgentLeftover(sessionID: "t", tool: .codex, projectPath: nil, lastSeen: base, endedBy: base, processes: [process(2)])]))
        XCTAssertEqual(model.leftovers.map(\.id), ["t"])
    }
    func testOldAgentsAreNotShownAfterALongPause() async {
        let model = model(), now = Date(); model.settings.retention = .week
        model.snapshot = Snapshot(timestamp: now, processes: [process(1)], cadence: 5, expectedCadence: 5, availability: .available)
        model.showAgentsForTesting(activity([leftover([process(1)])])); model.settings.paused = true
        await model.expireMemoryHistory(now: now.addingTimeInterval(890)); XCTAssertEqual(model.leftovers.count, 1)
        await model.expireMemoryHistory(now: now.addingTimeInterval(910)); XCTAssertTrue(model.leftovers.isEmpty)
    }
    func testClearingHistoryForgetsAgents() async {
        let model = model(); model.showAgentsForTesting(activity([leftover([process(1)])])); model.dismissLeftover("s"); model.selectedAgentID = "s"
        await model.clearHistory(); XCTAssertNil(model.selectedAgentID)
        model.showAgentsForTesting(activity([leftover([process(1)])])); XCTAssertEqual(model.leftovers.count, 1, "The dismissal is forgotten too")
    }
    func testKeepAwakeChoicesEndWhenTheySay() throws {
        XCTAssertEqual(KeepAwakeChoice.oneHour.end(after: base), base.addingTimeInterval(3600)); XCTAssertEqual(KeepAwakeChoice.eightHours.end(after: base), base.addingTimeInterval(8 * 3600))
        let morning = KeepAwakeChoice.morning.end(after: base); XCTAssertEqual(Calendar.current.component(.hour, from: morning), 7)
        XCTAssertGreaterThan(morning, base); XCTAssertLessThanOrEqual(morning.timeIntervalSince(base), 25 * 3600)
    }
    func testTheMenuBarShowsThatTheMacIsKeptAwake() {
        let model = model(); XCTAssertEqual(model.menuSymbol, "circle.hexagongrid")
        model.startKeepAwake(.oneHour)
        XCTAssertEqual(model.keepAwake.choice, .oneHour); XCTAssertEqual(model.menuSymbol, "cup.and.saucer.fill"); XCTAssertTrue(model.menuAccessibilityValue.contains("Awake until"))
        model.settings.paused = true; XCTAssertEqual(model.menuSymbol, "pause.circle"); XCTAssertTrue(model.menuAccessibilityValue.contains("Awake until"), "Still said while paused")
        model.keepAwake.stop(); XCTAssertNil(model.keepAwake.choice); XCTAssertEqual(model.menuAccessibilityValue, "Monitoring paused")
    }
    func testABatteryFloorAppliesToTheRunningSession() {
        let reading = PowerReading(onBattery: true, batteryPercent: 35, heat: .nominal, hasBattery: true)
        let model = AppModel(arguments: ["Amid"], keepAwake: KeepAwakeController(holder: Hold(), reading: { reading }))
        model.startKeepAwake(.oneHour); XCTAssertNotNil(model.keepAwake.session)
        model.setKeepAwakeBatteryFloor(40); XCTAssertEqual(model.settings.keepAwakeBatteryFloor, 40)
        XCTAssertNil(model.keepAwake.session); XCTAssertEqual(keepAwakeNote(lastEnd: model.keepAwake.lastEnd, interrupted: false), "Keep awake stopped at 35% battery.")
    }
    func testKeepAwakeTextFitsTheMac() {
        XCTAssertTrue(keepAwakeLimits(hasBattery: true, floor: 20).contains("Stops at 20% battery")); XCTAssertFalse(keepAwakeLimits(hasBattery: false, floor: 20).contains("battery"))
        XCTAssertNil(keepAwakeNote(lastEnd: .stopped, interrupted: false)); XCTAssertNil(keepAwakeNote(lastEnd: .timeReached, interrupted: false)); XCTAssertNotNil(keepAwakeNote(lastEnd: nil, interrupted: true))
    }
    func testAgentsAreSecondAndEveryScreenKeepsAShortcut() {
        XCTAssertEqual(Destination.allCases[1], .agents); XCTAssertEqual(Destination.agents.shortcut, "2"); XCTAssertEqual(Destination.settings.shortcut, "8")
    }
    /// Draws the panel and screen with made-up data. With AMID_RENDER_DIRECTORY set, the pictures are kept for review.
    func testTheScreensDrawWithAgents() throws {
        let model = model(); model.settings.retention = .week; model.fullWindowVisible = true; model.destination = .agents
        let agents = [process(100, name: "claude", runtime: "Claude Code CLI", project: "/work/storefront", cpu: 22), process(200, name: "claude", runtime: "Claude Code CLI", project: "/work/billing-api", cpu: 61), process(300, name: "codex", runtime: "Codex CLI", project: "/work/mobile-app", cpu: 4)]
        let others = [process(101, parent: 100, ports: [3000], cpu: 40), process(102, parent: 101, name: "esbuild", cpu: 82), process(103, parent: 100, name: "zsh", cpu: nil), process(201, parent: 200, name: "python3.13", ports: [8080]), process(400, name: "Safari", cpu: 3)]
        var tracker = AgentTracker(); var snapshot = Snapshot(timestamp: base, processes: agents + others, cadence: 5, expectedCadence: 5, availability: .available)
        snapshot.system.memory.physical = 16 << 30; snapshot.system.memory.pressure = .normal
        model.snapshot = snapshot
        var activity = tracker.observe(snapshot); XCTAssertEqual(activity.sessions.count, 3); activity.leftovers = [leftover([process(500, ports: [4000])])]
        model.showAgentsForTesting(activity, applications: ResourceGroup.applications(snapshot))
        model.startKeepAwake(.morning)
        let directory = ProcessInfo.processInfo.environment["AMID_RENDER_DIRECTORY"]
        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let background = Color(nsColor: .windowBackgroundColor)
            for (kind, view) in [("panel", AnyView(MenuPanel(model: model))), ("agents", AnyView(AgentsScreen(model: model).frame(width: 940, height: 1100))), ("window", AnyView(MainWindow(model: model).frame(width: 1180, height: 780)))] {
                let host = NSHostingView(rootView: view.background(background).environment(\.colorScheme, scheme)); host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                // Never put on screen; a split view only lays itself out inside a window.
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false); window.isReleasedWhenClosed = false
                window.contentView = host; host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.2)); model.fullWindowVisible = true; host.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
                XCTAssertGreaterThan(image.pixelsHigh, 200)
                if let directory { try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(kind)-\(name).png")) }
            }
        }
        model.keepAwake.stop()
    }
}

import XCTest
import SwiftUI
@testable import AmidCore
@testable import AmidApp

private final class Flag: @unchecked Sendable { private(set) var value = false; func set() { value = true } }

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
    private final class Hold: PowerAssertionHolding { func hold(for seconds: TimeInterval, display: Bool) -> PowerHoldResult { .held }; func release() {} }
    private func model(battery: Bool = true) -> AppModel {
        let reading = PowerReading(onBattery: false, batteryPercent: battery ? 80 : nil, heat: .nominal, hasBattery: battery)
        return AppModel(arguments: ["Amid"], keepAwake: KeepAwakeController(holder: Hold(), reading: { reading }))
    }

    func testDurationsUseTwoUnitsAndNeverSeconds() {
        XCTAssertEqual(durationText(59), "under 1 min"); XCTAssertEqual(durationText(-5), "under 1 min")
        XCTAssertEqual(durationText(60), "1 min"); XCTAssertEqual(durationText(119), "1 min", "Never rounded up")
        XCTAssertEqual(durationText(3 * 3600 + 12 * 60), "3 hr, 12 min"); XCTAssertEqual(durationText(26 * 3600 + 59), "1 day, 2 hr")
    }
    private func session(_ pid: Int32, _ project: String?, folder: String? = nil, cpu: Double? = 10, quiet: TimeInterval? = nil, unread: Int = 0, ports: [UInt16] = []) -> AgentSession {
        var agent = process(pid, name: "claude", runtime: "Claude Code CLI", project: project, cpu: cpu); agent.workingDirectory = folder.map { "\(project ?? "")/\($0)" }
        return AgentSession(tool: .claudeCode, root: agent, processes: [agent, process(pid + 1, parent: pid, name: "vitest", ports: ports, cpu: 0)], quietSince: quiet.map { base.addingTimeInterval(-$0) }, unreadCount: unread)
    }
    private func row(_ session: AgentSession, _ name: String = "shop") -> AgentRow { AgentRow(session, name: name, now: base) }
    func testARowSaysWhereQuietAndWhatIsMissing() {
        XCTAssertEqual(row(session(1, "/work/shop", folder: "apps/web")).place, "Claude Code in apps/web"); XCTAssertEqual(row(session(1, "/work/shop")).place, "Claude Code")
        XCTAssertNil(row(session(1, nil, quiet: 299)).quiet, "Only a pause"); XCTAssertEqual(row(session(1, nil, quiet: 14 * 60 + 20)).quiet, "14 min")
        XCTAssertEqual(row(session(1, nil)).memory, "400 MB"); XCTAssertEqual(row(session(1, nil, unread: 2)).memory, "400 MB+"); XCTAssertEqual(row(session(1, nil, cpu: nil)).cpu(cores: 8), "0.0%+")
        XCTAssertEqual(shareText(nil, cores: 8), "—")
        var hidden = session(1, nil).processes; for i in hidden.indices { hidden[i].memoryBytes = nil }
        let unknown = row(AgentSession(tool: .claudeCode, root: hidden[0], processes: hidden)); XCTAssertEqual(unknown.memory, "Unavailable"); XCTAssertEqual(unknown.memoryDetail, "Unavailable")
        XCTAssertEqual(row(session(1, nil, unread: 2)).memoryDetail, "at least 400 MB"); XCTAssertEqual(row(session(1, nil)).memoryDetail, "400 MB")
    }
    func testSearchFindsAgentsByWhatTheRowAndItsProcessesSay() {
        let row = row(session(1, "/work/shop", folder: "apps/web", ports: [5173]), "Storefront")
        for found in ["store", "apps/WEB", "claude code", "5173", " vites "] { XCTAssertTrue(row.matches(found), found) }
        XCTAssertTrue(row.matches("  ")); XCTAssertFalse(row.matches("codex"))
    }
    func testTheBusiestAgentLeadsAndIdleOnesKeepTheirPlaces() {
        let rows = [row(session(30, nil, cpu: 0)), row(session(10, nil, cpu: 0)), row(session(20, nil, cpu: 50)), row(session(40, nil, cpu: nil))]
        XCTAssertEqual(AgentRow.busiest(rows).map(\.session.root.identity.pid), [20, 10, 30, 40])
    }
    func testOneSentenceSumsUpTheAgents() {
        let rows = [row(session(10, nil, cpu: 80)), row(session(20, nil, cpu: 0))]
        XCTAssertEqual(agentsUsage(rows, cores: 8), "10.0% of this Mac's CPU and 800 MB of memory")
        XCTAssertEqual(agentsUsage([row(session(10, nil, cpu: 80, unread: 1))], cores: 8), "at least 10.0% of this Mac's CPU and at least 400 MB of memory"); XCTAssertNil(agentsUsage([], cores: 8))
        XCTAssertEqual(agentsCount(2, live: true), "2 agents running"); XCTAssertEqual(agentsCount(2, live: false), "2 agents when monitoring stopped")
        XCTAssertEqual(agentsCount(0, live: true), "No agents running"); XCTAssertEqual(agentsCount(0, live: false), "No agents when monitoring stopped")
    }
    func testOverviewShowsAgentsFirstAndLeavesThemOutOfTheApps() {
        let agent = session(100, "/work/shop", cpu: 90), other = process(500, name: "Xcode", cpu: 30)
        let snapshot = Snapshot(timestamp: base, processes: agent.processes + [other], cadence: 5, expectedCadence: 5, availability: .available)
        let gone = leftover([process(600, ports: [4000])])
        let value = OverviewPresentation(snapshot: snapshot, applications: ResourceGroup.applications(snapshot), projects: [], agents: (0..<7).map { _ in row(agent) }, leftovers: [gone])
        XCTAssertEqual(value.agentCount, 7); XCTAssertEqual(value.agents.count, 5); XCTAssertEqual(value.agents.first?.name, "shop"); XCTAssertEqual(value.busiest.map(\.name), ["Xcode"], "The agent is already above")
        XCTAssertEqual(value.leftRunning, "node on port 4000 was left running by an agent that ended \(momentText(gone.endedBy, now: base)). It uses 200 MB."); XCTAssertEqual(value.leftRunningID, "s")
        XCTAssertEqual(leftRunningText([leftover([process(1)], seen: 0, ended: 3600)], now: base), "node was left running by an agent that has ended. It uses 200 MB.")
        XCTAssertNil(leftRunningText([])); XCTAssertEqual(leftRunningText([gone, gone]), "Left running by 2 agents")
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
        let model = model(); XCTAssertTrue(model.leftovers.isEmpty)
        model.showAgentsForTesting(activity([leftover([process(1)])])); model.dismissLeftover("s"); XCTAssertTrue(model.leftovers.isEmpty)
        model.showAgentsForTesting(activity([leftover([process(1)]), AgentLeftover(sessionID: "t", tool: .codex, projectPath: nil, lastSeen: base, endedBy: base, processes: [process(2)])]))
        XCTAssertEqual(model.leftovers.map(\.id), ["t"])
    }
    func testADismissedLeftoverComesBackForWhatNobodyHasSeen() {
        let model = model(), server = process(1, ports: [3000]); model.snapshot = Snapshot(timestamp: Date(timeIntervalSince1970: 1100), cadence: 5, availability: .available)
        func show(_ processes: [ProcessSample]) -> Int { model.showAgentsForTesting(activity([leftover(processes)])); return model.leftovers.count }
        XCTAssertEqual(show([server, process(2)]), 1); model.dismissLeftover("s")
        XCTAssertEqual(show([server, process(2)]), 0); XCTAssertEqual(show([server]), 0, "Less than before is nothing new")
        XCTAssertEqual(show([server, process(3)]), 0, "Started a minute ago; helpers come and go")
        XCTAssertEqual(show([server, process(3, ports: [4000])]), 1, "Another port is open"); XCTAssertEqual(show([process(1, ports: [3000, 3001])]), 1)
        model.snapshot.timestamp = Date(timeIntervalSince1970: 1003 + 600); XCTAssertEqual(show([server, process(3)]), 1, "It stayed too")
        model.dismissLeftover("s"); XCTAssertEqual(show([server, process(3)]), 0)
    }
    func testSearchHidesLeftoversTooAndOpeningAnAgentEndsIt() {
        let left = leftover([process(1, ports: [4000])]), model = model(), before = model.agentNavigationRevision
        for found in ["", "claude", "SHOP", "4000", "node"] { XCTAssertTrue(left.matches(found, project: "shop"), found) }
        XCTAssertFalse(left.matches("storefront", project: "shop")); XCTAssertFalse(left.matches("shop", project: nil))
        model.openAgent("s"); XCTAssertNotEqual(model.agentNavigationRevision, before)
    }
    func testWhatCouldNotBeReadIsSaid() {
        let whole = row(session(1, nil, ports: [])), part = row(session(1, nil, unread: 1)), unknown = row(session(1, nil, cpu: nil, unread: 0))
        XCTAssertEqual(whole.cpu(cores: 1), "10.0%"); XCTAssertEqual(whole.portsSeen, "None"); XCTAssertEqual(whole.cpuDetail(cores: 1), "10.0%")
        XCTAssertEqual(part.cpu(cores: 1), "10.0%+"); XCTAssertEqual(part.cpuDetail(cores: 1), "at least 10.0%"); XCTAssertEqual(part.portsSeen, "Some ports can't be read")
        XCTAssertEqual(unknown.cpu(cores: 1), "0.0%+", "The agent itself has no reading")
        var denied = session(1, "/work/shop").processes; denied[1].portAvailability = .denied
        let snapshot = Snapshot(timestamp: base, processes: denied, cadence: 5, expectedCadence: 5, availability: .available)
        let value = OverviewPresentation(snapshot: snapshot, applications: [], projects: [ResourceGroup(id: "/work/shop", name: "shop", processes: denied)], agents: [row(AgentSession(tool: .claudeCode, root: denied[0], processes: denied))])
        XCTAssertEqual(value.agents.first?.portsRead, false); XCTAssertEqual(value.projects.first?.portsRead, false)
        XCTAssertEqual(agentsUsage([part], cores: 1), "at least 10.0% of this Mac's CPU and at least 400 MB of memory")
    }
    func testOldAgentsAreNotShownAfterALongPause() async {
        let model = model(), now = Date(); model.settings.retention = .week
        model.snapshot = Snapshot(timestamp: now, processes: [process(1)], cadence: 5, expectedCadence: 5, availability: .available)
        model.showAgentsForTesting(activity([leftover([process(1)])])); model.settings.paused = true
        await model.expireMemoryHistory(now: now.addingTimeInterval(890)); XCTAssertEqual(model.leftovers.count, 1)
        await model.expireMemoryHistory(now: now.addingTimeInterval(910)); XCTAssertTrue(model.leftovers.isEmpty)
    }
    func testALongPauseForgetsAgentsOnlyWithoutSavedHistory() async {
        for (retention, kept) in [(HistoryRetention.week, "s"), (.off, nil)] {
            let model = model(), now = Date(); model.settings.retention = retention
            model.snapshot = Snapshot(timestamp: now, processes: [process(1)], cadence: 5, expectedCadence: 5, availability: .available)
            model.selectedAgentID = "s"; model.settings.paused = true
            await model.expireMemoryHistory(now: now.addingTimeInterval(910)); XCTAssertEqual(model.selectedAgentID, kept, "\(retention)")
        }
    }
    func testClearingHistoryForgetsAgents() async {
        let model = model(); model.showAgentsForTesting(activity([leftover([process(1)])])); model.dismissLeftover("s"); model.selectedAgentID = "s"
        await model.clearHistory(); XCTAssertNil(model.selectedAgentID)
        model.showAgentsForTesting(activity([leftover([process(1)])])); XCTAssertEqual(model.leftovers.count, 1, "The dismissal is forgotten too")
    }
    func testKeepAwakeChoicesEndWhenTheySay() throws {
        XCTAssertEqual(KeepAwakeChoice.oneHour.end(after: base), base.addingTimeInterval(3600)); XCTAssertEqual(KeepAwakeChoice.eightHours.end(after: base), base.addingTimeInterval(8 * 3600))
        let morning = try XCTUnwrap(KeepAwakeChoice.morning.end(after: base)); XCTAssertNil(KeepAwakeChoice.indefinitely.end(after: base)); XCTAssertEqual(Calendar.current.component(.hour, from: morning), 7)
        XCTAssertGreaterThan(morning, base); XCTAssertLessThanOrEqual(morning.timeIntervalSince(base), 25 * 3600)
    }
    func testTheMenuBarShowsThatTheMacIsKeptAwake() {
        let model = model(); XCTAssertEqual(model.menuSymbol, "circle.hexagongrid")
        model.startKeepAwake(.oneHour)
        XCTAssertEqual(model.keepAwake.choice, .oneHour); XCTAssertEqual(model.menuSymbol, "cup.and.saucer.fill"); XCTAssertTrue(model.menuAccessibilityValue.contains("Awake until"))
        model.settings.paused = true; XCTAssertEqual(model.menuSymbol, "pause.circle"); XCTAssertTrue(model.menuAccessibilityValue.contains("Awake until"), "Still said while paused")
        model.keepAwake.stop(); XCTAssertNil(model.keepAwake.choice); XCTAssertEqual(model.menuAccessibilityValue, "Monitoring paused")
    }
    func testNotEvenTheBatteryIsReadBeforeTheFirstChoice() {
        final class Count { var reads = 0 }; let count = Count()
        let model = AppModel(arguments: ["Amid"], keepAwake: KeepAwakeController(holder: Hold(), reading: { count.reads += 1; return PowerReading(onBattery: false, batteryPercent: 80, heat: .nominal, hasBattery: true) }))
        XCTAssertFalse(model.hasBattery); XCTAssertEqual(count.reads, 0)
        model.settings.retention = .week; XCTAssertTrue(model.hasBattery); XCTAssertEqual(count.reads, 1)
    }
    func testABatteryFloorAppliesToTheRunningSession() {
        let reading = PowerReading(onBattery: true, batteryPercent: 35, heat: .nominal, hasBattery: true)
        let model = AppModel(arguments: ["Amid"], keepAwake: KeepAwakeController(holder: Hold(), reading: { reading }))
        model.startKeepAwake(.oneHour); XCTAssertNotNil(model.keepAwake.session)
        model.setKeepAwakeBatteryFloor(40); XCTAssertEqual(model.settings.keepAwakeBatteryFloor, 40)
        XCTAssertNil(model.keepAwake.session); XCTAssertEqual(keepAwakeNote(lastEnd: model.keepAwake.lastEnd, interrupted: false), "Keep awake stopped at 35% battery.")
    }
    func testKeepAwakeTextFitsTheMac() {
        XCTAssertTrue(keepAwakeLimits(hasBattery: true, floor: 20, display: false).contains("at 20% battery")); XCTAssertFalse(keepAwakeLimits(hasBattery: false, floor: 20, display: true).contains("battery"))
        XCTAssertNil(keepAwakeNote(lastEnd: .stopped, interrupted: false)); XCTAssertNil(keepAwakeNote(lastEnd: .timeReached, interrupted: false)); XCTAssertNotNil(keepAwakeNote(lastEnd: nil, interrupted: true))
    }
    func testAgentsAreSecondAndEveryScreenKeepsAShortcut() {
        XCTAssertEqual(Destination.allCases[1], .agents); XCTAssertEqual(Destination.agents.shortcut, "2"); XCTAssertEqual(Destination.settings.shortcut, "8")
    }
    func testAHiddenWindowDoesNotFollowSamples() {
        for visible in [true, false] {
            let model = model(); model.settings.retention = .week; model.fullWindowVisible = visible; let redrawn = Flag()
            withObservationTracking { _ = AgentsScreen(model: model).body } onChange: { redrawn.set() }
            model.snapshot = Snapshot(timestamp: base, processes: [process(1)], cadence: 5, expectedCadence: 5, availability: .available)
            XCTAssertEqual(redrawn.value, visible)
        }
    }
    func testOverviewSaysAtOnceThatMonitoringStopped() {
        let model = model(); model.settings.retention = .week; model.fullWindowVisible = true
        model.snapshot = Snapshot(timestamp: Date(), processes: [process(1)], cadence: 5, expectedCadence: 5, availability: .available)
        model.updateOverviewPresentation(); XCTAssertTrue(model.overviewPresentation.live)
        XCTAssertTrue(model.awaitingFirstSample, "Nothing was measured by this copy yet")
        model.togglePause(); XCTAssertFalse(model.overviewPresentation.live); XCTAssertFalse(model.awaitingFirstSample)
        // Resumed, but the reading on screen is still the one from before.
        model.togglePause(); XCTAssertFalse(model.readingsAreLive); XCTAssertEqual(model.overviewStatusTitle, "Resuming"); XCTAssertEqual(model.statusTitle, "Resuming")
        model.updateOverviewPresentation(); XCTAssertFalse(model.overviewPresentation.live)
        model.togglePause()
    }
    func testThePanelPromisesASampleOnlyWhenOneIsComing() async {
        let model = model(); model.settings.retention = .week; XCTAssertTrue(model.awaitingFirstSample)
        await model.setSuspension("sleep", enabled: true); XCTAssertFalse(model.awaitingFirstSample)
    }
    func testSleepDuringAResumeLeavesNothingResuming() async {
        let model = model(); model.settings.retention = .week; model.settings.paused = true
        model.togglePause(); XCTAssertEqual(model.statusTitle, "Resuming")
        await model.setSuspension("sleep", enabled: true); XCTAssertEqual(model.statusTitle, "Sleeping")
        // Awake again, before the first new reading.
        let wake = Task { await model.setSuspension("sleep", enabled: false) }
        while model.statusTitle == "Sleeping" { await Task.yield() }
        XCTAssertEqual(model.statusTitle, "Measurements unavailable"); XCTAssertEqual(model.overviewStatusTitle, "Measurements unavailable")
        await wake.value; model.togglePause()
    }
    func testAClosedMenuPanelDoesNotFollowSamples() {
        for visible in [true, false] {
            let model = model(); model.settings.retention = .week; model.menuPanelVisible = visible
            let redrawn = Flag()
            withObservationTracking { _ = MenuPanel(model: model).body } onChange: { redrawn.set() }
            model.snapshot = Snapshot(timestamp: base, processes: [process(1)], cadence: 5, expectedCadence: 5, availability: .available)
            model.showAgentsForTesting(activity([leftover([process(500)])]), applications: [])
            XCTAssertEqual(redrawn.value, visible)
            model.menuPanelVisible = true; XCTAssertTrue(redrawn.value, "Opening it again draws it")
        }
    }
    func testTheMenuPanelSaysWhenItsWindowClosesAndReopens() {
        var states: [Bool] = []
        let window = NSWindow(contentRect: .init(x: -9000, y: -9000, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: true); window.isReleasedWhenClosed = false
        window.contentView = MenuBarPanelMarker.MarkerView { states.append($0) }
        XCTAssertTrue(DockPresenceController.menuBarPanels.contains(window)); XCTAssertEqual(states, [], "Nothing is said before it has opened")
        window.orderFrontRegardless(); XCTAssertEqual(states.last, true); window.orderOut(nil); XCTAssertEqual(states.last, false)
        window.orderFrontRegardless(); XCTAssertEqual(states.last, true, "At once, before it is drawn"); window.close(); XCTAssertEqual(states.last, false)
    }
    func testAMemoryHolderOpensItsOwnApplication() {
        let id = "executable:/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
        var machine = process(1); machine.applicationID = id; machine.memoryBytes = 9 << 30
        let groups = ResourceGroup.applications(Snapshot(timestamp: base, processes: [machine], cadence: 5, expectedCadence: 5, availability: .available))
        let holder = MemoryHolder.largest(1, applications: groups, sessions: [])[0]
        XCTAssertEqual(holder.kind, .virtualMachine(id)); XCTAssertEqual(holder.applicationID, id, "Its row opens that application, not the agents")
    }
    func testMemoryNamesItsMethodWhenItIsNotFootprint() {
        func text(_ method: MemoryMethod) -> String {
            var value = process(1); value.memoryBytes = 1 << 30; value.memoryMethod = method
            return memoryText(ResourceGroup.applications(Snapshot(timestamp: base, processes: [value], cadence: 5, expectedCadence: 5, availability: .available))[0])
        }
        XCTAssertTrue(text(.rss).hasSuffix(" RSS"), text(.rss)); XCTAssertEqual(text(.footprint) + " RSS", text(.rss))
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
        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for (kind, view) in [("panel", AnyView(MenuPanel(model: model))), ("awake", AnyView(KeepAwakeSection(model: model, inPanel: false).padding(18).frame(width: 380))), ("agents", AnyView(AgentsScreen(model: model).frame(width: 940, height: 1100))), ("window", AnyView(MainWindow(model: model).frame(width: 1180, height: 780)))] {
                try drawForReview(view, "\(kind)-\(name)", scheme, model)
            }
        }
        model.keepAwake.stop()
    }
}

/// Lays a view out as its window would. With AMID_RENDER_DIRECTORY set, the picture is kept for review.
@MainActor
func drawForReview(_ view: some View, _ name: String, _ scheme: ColorScheme, _ model: AppModel) throws {
    let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)); host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    // Never put on screen; a split view only lays itself out inside a window.
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false); window.isReleasedWhenClosed = false
    window.contentView = host; host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.2)); model.fullWindowVisible = true; host.layoutSubtreeIfNeeded()
    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
    XCTAssertGreaterThan(image.pixelsHigh, 200, name)
    if let directory = ProcessInfo.processInfo.environment["AMID_RENDER_DIRECTORY"] { try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")) }
}

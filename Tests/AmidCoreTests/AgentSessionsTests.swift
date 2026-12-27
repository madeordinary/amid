import XCTest
@testable import AmidCore

final class AgentSessionsTests: XCTestCase, @unchecked Sendable {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private func process(_ pid: Int32, parent: Int32 = 1, runtime: String? = nil, project: String? = nil, port: UInt16? = nil, start: UInt64? = nil,
                         cpu: Double? = 1, memory: UInt64? = 100) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "fixture", pid: pid, uid: 501, startSeconds: start ?? UInt64(1000 + pid), startMicroseconds: 0), parentPID: parent,
                      executable: "/fixture/\(pid)", name: "p\(pid)", runtime: runtime, cpuPercent: cpu, memoryBytes: memory, memoryMethod: .footprint,
                      projectPath: project, applicationID: "executable:/fixture/\(pid)", applicationName: "p\(pid)", groupingReason: "fixture",
                      endpoints: port.map { [Endpoint(address: "127.0.0.1", port: $0, family: "IPv4", scope: "Loopback")] } ?? [], portAvailability: .available, observedSince: base)
    }
    private func claude(_ pid: Int32, parent: Int32 = 1, project: String? = "/work/site", port: UInt16? = nil) -> ProcessSample {
        process(pid, parent: parent, runtime: "Claude Code CLI", project: project, port: port)
    }
    private func snapshot(_ seconds: Double, _ processes: [ProcessSample], _ availability: Availability = .available) -> Snapshot {
        Snapshot(timestamp: base.addingTimeInterval(seconds), processes: processes, cadence: 5, expectedCadence: 5, availability: availability)
    }
    private func pids(_ processes: [ProcessSample]) -> [Int32] { processes.map(\.identity.pid) }

    func testEachAgentIsOneRowWithEverythingItStarted() {
        var tracker = AgentTracker()
        let activity = tracker.observe(snapshot(0, [process(50), claude(100, parent: 50, port: 61000), process(101, parent: 100, port: 3000), process(102, parent: 101),
                                                    claude(200, parent: 50, project: "/work/api"), process(201, parent: 200), process(300)]))
        XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100, 101, 102], [200, 201]])
        XCTAssertEqual(activity.sessions.map(\.projectPath), ["/work/site", "/work/api"])
        XCTAssertEqual(activity.sessions[0].usage.memoryBytes, 300); XCTAssertEqual(activity.sessions[0].usage.cpuPercent, 3)
        XCTAssertEqual(activity.sessions[0].listeners.map(\.port), [3000], "The agent's own private port is not a server it started")
        XCTAssertTrue(activity.leftovers.isEmpty)
    }
    func testTheTreeShowsWhoStartedWhat() {
        let agent = claude(100), detached = process(140, parent: 1), first = process(110, parent: 100), second = process(120, parent: 100), child = process(130, parent: 110)
        let session = AgentSession(tool: .claudeCode, root: agent, processes: [agent, detached, second, child, first])
        XCTAssertEqual(pids(session.outline.map(\.process)), [100, 110, 130, 120, 140]); XCTAssertEqual(session.outline.map(\.depth), [0, 1, 2, 1, 1])
        // Two processes recorded as each other's parent are still both listed, once.
        let loop = AgentSession(tool: .codex, root: agent, processes: [agent, process(210, parent: 211), process(211, parent: 210)])
        XCTAssertEqual(Set(pids(loop.outline.map(\.process))), [100, 210, 211]); XCTAssertEqual(loop.outline.count, 3)
    }
    func testAnAgentStartedByAnAgentBelongsToTheOuterOne() {
        var tracker = AgentTracker()
        let nested = process(120, parent: 110, runtime: "Codex CLI")
        // Listed before its ancestors: the result must not depend on snapshot order.
        let activity = tracker.observe(snapshot(0, [process(130, parent: 120), nested, process(110, parent: 100), claude(100)]))
        XCTAssertEqual(activity.sessions.count, 1); XCTAssertEqual(activity.sessions[0].tool, .claudeCode)
        XCTAssertEqual(pids(activity.sessions[0].processes), [100, 130, 120, 110])
    }
    func testAReusedParentPIDAndAParentLoopNeverJoinASession() {
        var tracker = AgentTracker()
        let orphan = process(90, parent: 100, start: 500) // Older than the agent that now has its parent's PID.
        let a = process(210, parent: 211, start: 900), b = process(211, parent: 210, start: 900)
        let activity = tracker.observe(snapshot(0, [orphan, claude(100), a, b]))
        XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100]])
    }
    func testADetachedProcessStaysWithItsRunningSession() {
        var tracker = AgentTracker()
        _ = tracker.observe(snapshot(0, [claude(100), process(101, parent: 100), process(102, parent: 101)]))
        let activity = tracker.observe(snapshot(5, [claude(100), process(102, parent: 1), process(103, parent: 102)]))
        XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100, 102, 103]])
    }
    func testWhatOutlivesItsAgentIsLeftOverAfterTheGracePeriod() {
        var tracker = AgentTracker()
        _ = tracker.observe(snapshot(0, [claude(100), process(101, parent: 100, port: 3000)]))
        let server = process(101, parent: 1, port: 3000)
        XCTAssertTrue(tracker.observe(snapshot(5, [server])).leftovers.isEmpty, "Helpers take a moment to exit")
        XCTAssertTrue(tracker.observe(snapshot(600, [server])).leftovers.isEmpty)
        let left = tracker.observe(snapshot(605, [server, process(102, parent: 101)])).leftovers
        XCTAssertEqual(left.count, 1); XCTAssertEqual(pids(left[0].processes), [101, 102], "What a leftover starts is left over too")
        XCTAssertEqual(left[0].tool, .claudeCode); XCTAssertEqual(left[0].projectPath, "/work/site"); XCTAssertEqual(left[0].listeners.map(\.port), [3000])
        XCTAssertEqual(left[0].lastSeen, base); XCTAssertEqual(left[0].endedBy, base.addingTimeInterval(5))
        XCTAssertTrue(tracker.observe(snapshot(610, [process(900)])).leftovers.isEmpty)
        XCTAssertTrue(tracker.observe(snapshot(2000, [process(101, port: 3000, start: 9999)])).leftovers.isEmpty, "A new process at the same PID was never the agent's")
    }
    func testANestedAgentThatOutlivesTheOuterOneBecomesItsOwnSession() {
        var tracker = AgentTracker()
        let inner = process(110, parent: 100, runtime: "Codex CLI", project: "/work/site"), work = process(111, parent: 110)
        XCTAssertEqual(tracker.observe(snapshot(0, [claude(100), inner, work, process(120, parent: 100)])).sessions.map { pids($0.processes) }, [[100, 110, 111, 120]])
        let orphan = process(110, parent: 1, runtime: "Codex CLI", project: "/work/site")
        _ = tracker.observe(snapshot(5, [orphan, work, process(120)]))
        let activity = tracker.observe(snapshot(700, [orphan, work, process(120)]))
        XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[110, 111]]); XCTAssertEqual(activity.sessions[0].tool, .codex)
        XCTAssertEqual(activity.leftovers.map { pids($0.processes) }, [[120]], "Only what no running agent owns is left over")
    }
    func testAServerStaysWithTheNestedAgentThatStartedIt() {
        let inner = process(110, parent: 100, runtime: "Codex CLI"), orphan = process(110, parent: 1, runtime: "Codex CLI"), server = process(111, port: 3000), helper = process(112, parent: 111)
        // The outer agent ends and the inner one goes on.
        var tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [claude(100), inner, process(111, parent: 110, port: 3000)])); _ = tracker.observe(snapshot(5, [claude(100), inner, server, helper]))
        for second in [10.0, 700] {
            let activity = tracker.observe(snapshot(second, [orphan, server, helper])); XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[110, 111, 112]], "\(second)"); XCTAssertTrue(activity.leftovers.isEmpty)
        }
        _ = tracker.observe(snapshot(705, [server, helper])); XCTAssertEqual(tracker.observe(snapshot(1400, [server, helper])).leftovers.first?.tool, .codex)
        // The outer agent can't be read for a moment, so the inner one looks like its own session.
        tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [claude(100), inner, process(111, parent: 110, port: 3000)]))
        var missed = snapshot(5, [inner, process(111, parent: 110, port: 3000)]); missed.unread = [claude(100).identity]; _ = tracker.observe(missed)
        for second in [10.0, 700] {
            let activity = tracker.observe(snapshot(second, [claude(100), inner, server])); XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100, 110, 111]], "\(second)"); XCTAssertTrue(activity.leftovers.isEmpty)
        }
    }
    func testAnyRunningAgentAboveKeepsWhatItStarted() {
        // Claude started Codex, which started Copilot, which started the server. Only the one in the middle goes on.
        let codex = process(110, parent: 100, runtime: "Codex CLI"), copilot = process(120, parent: 110, runtime: "GitHub Copilot CLI"), server = process(130, port: 3000)
        XCTAssertNotNil(AgentTool(runtime: "GitHub Copilot CLI"))
        var tracker = AgentTracker(); XCTAssertEqual(tracker.observe(snapshot(0, [claude(100), codex, copilot, process(130, parent: 120, port: 3000)])).sessions.map { pids($0.processes) }, [[100, 110, 120, 130]])
        for second in [5.0, 700] { let activity = tracker.observe(snapshot(second, [process(110, runtime: "Codex CLI"), server])); XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[110, 130]], "\(second)"); XCTAssertTrue(activity.leftovers.isEmpty) }
        // The outer one can't be read for a moment; then the inner one has ended.
        tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [claude(100), codex, process(130, parent: 110, port: 3000)]))
        var missed = snapshot(5, [codex, process(130, parent: 110, port: 3000)]); missed.unread = [claude(100).identity]; _ = tracker.observe(missed)
        for second in [10.0, 700] { let activity = tracker.observe(snapshot(second, [claude(100), server])); XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100, 130]], "\(second)"); XCTAssertTrue(activity.leftovers.isEmpty) }
        // One of the two ends while the other can't be read for a long time. Once that has ended too, the server was left.
        for (unread, first) in [(claude(100), [codex, process(130, parent: 110, port: 3000)]), (codex, [process(130, parent: 110, port: 3000)])] {
            tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [claude(100), codex, process(130, parent: 110, port: 3000)]))
            for (second, processes) in [(5.0, first), (10, [server]), (700, [server]), (1400, [server])] { var missed = snapshot(second, processes); missed.unread = [unread.identity]; XCTAssertTrue(tracker.observe(missed).leftovers.isEmpty, "\(unread.name) \(second)") }
            _ = tracker.observe(snapshot(1405, [server])); XCTAssertEqual(tracker.observe(snapshot(2100, [server])).leftovers.map { pids($0.processes) }, [[130]], unread.name)
        }
        // Detached from its own starter, the inner agent hands what it left to the outer one, which still runs.
        tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [claude(100), codex, process(130, parent: 110, port: 3000)])); _ = tracker.observe(snapshot(5, [claude(100), process(110, runtime: "Codex CLI"), process(130, parent: 110, port: 3000)]))
        for second in [10.0, 700] { XCTAssertTrue(tracker.observe(snapshot(second, [claude(100), server])).leftovers.isEmpty, "\(second)") }
    }
    func testAnAgentThatBecameAnotherProgramStaysEnded() {
        var agent = claude(100); agent.program = 7; let work = process(101, parent: 100)
        var tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [agent, work])); agent.runtime = nil; agent.program = 8; _ = tracker.observe(snapshot(5, [agent, work]))
        agent.program = nil; XCTAssertTrue(tracker.observe(snapshot(10, [agent, work])).sessions.isEmpty, "One incomplete reading"); agent.program = 8
        var missed = snapshot(590, [work]); missed.unread = [agent.identity]; _ = tracker.observe(missed)
        let left = tracker.observe(snapshot(606, [agent, work])).leftovers.first; XCTAssertEqual(left?.endedBy, base.addingTimeInterval(5)); XCTAssertEqual(left?.lastSeen, base)
        // Its program was not known for one reading before it changed.
        agent = claude(100); agent.program = 7; tracker = AgentTracker(); _ = tracker.observe(snapshot(0, [agent])); agent.program = nil; _ = tracker.observe(snapshot(5, [agent]))
        agent.runtime = nil; agent.program = 8; XCTAssertTrue(tracker.observe(snapshot(10, [agent])).sessions.isEmpty)
    }
    func testAnAgentWhoseFileWasRenamedByAnUpdateIsStillRunning() {
        var tracker = AgentTracker()
        _ = tracker.observe(snapshot(0, [claude(100), process(101, parent: 100)]))
        var renamed = claude(100); renamed.runtime = nil
        for second in [5.0, 700, 1400] {
            let activity = tracker.observe(snapshot(second, [renamed, process(101, parent: 100)]))
            XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100, 101]], "\(second)"); XCTAssertTrue(activity.leftovers.isEmpty)
        }
        _ = tracker.observe(snapshot(1405, [process(101)]))
        let left = tracker.observe(snapshot(2100, [process(101)])).leftovers
        XCTAssertEqual(left.first?.lastSeen, base.addingTimeInterval(1400)); XCTAssertEqual(left.first?.endedBy, base.addingTimeInterval(1405))
    }
    func testARenamedAgentSurvivesAMissedReadingAndKeepsItsNestedAgent() {
        var tracker = AgentTracker(); let nested = process(110, parent: 100, runtime: "Codex CLI"), server = process(101, parent: 100)
        _ = tracker.observe(snapshot(0, [claude(100), server, nested]))
        var renamed = claude(100); renamed.runtime = nil
        XCTAssertEqual(tracker.observe(snapshot(5, [renamed, server, nested])).sessions.map { pids($0.processes) }, [[100, 101, 110]], "Still one session")
        _ = tracker.observe(snapshot(10, [server])) // One failed read of the agent.
        for second in [15.0, 900] {
            let activity = tracker.observe(snapshot(second, [renamed, server]))
            XCTAssertEqual(activity.sessions.map { pids($0.processes) }, [[100, 101]], "\(second)"); XCTAssertTrue(activity.leftovers.isEmpty)
        }
    }
    func testADetachedServerThatCannotBeReadForAMomentKeepsItsAgent() {
        var tracker = AgentTracker(); let server = process(101, port: 3000)
        _ = tracker.observe(snapshot(0, [claude(100), process(101, parent: 100, port: 3000), process(102, parent: 100)]))
        _ = tracker.observe(snapshot(5, [claude(100), server, process(102)]))
        var missed = snapshot(10, [claude(100), process(102)]); missed.unread = [server.identity]
        let during = tracker.observe(missed).sessions
        XCTAssertEqual(during.map { pids($0.processes) }, [[100, 102]]); XCTAssertEqual(during.first?.unreadCount, 1, "It still runs, so the totals are at least these")
        XCTAssertEqual(tracker.observe(snapshot(15, [claude(100), server, process(102)])).sessions.map { pids($0.processes) }, [[100, 101, 102]])
        // The agent ends, and then nothing of it can be read for a while.
        _ = tracker.observe(snapshot(20, [server])); missed = snapshot(25, [process(900)]); missed.unread = [server.identity]
        XCTAssertTrue(tracker.observe(missed).leftovers.isEmpty)
        let left = tracker.observe(snapshot(620, [server])).leftovers
        XCTAssertEqual(left.map { pids($0.processes) }, [[101]]); XCTAssertEqual(left.first?.endedBy, base.addingTimeInterval(20))
        _ = tracker.observe(snapshot(625, [])); XCTAssertTrue(tracker.observe(snapshot(630, [server])).leftovers.isEmpty, "Neither read nor running: it has ended")
    }
    func testAnAgentThatBecomesAnotherProgramHasEnded() {
        for (program, stays) in [(UInt64(7), true), (8, false), (nil, true)] {
            var tracker = AgentTracker(); var agent = claude(100); agent.program = 7
            _ = tracker.observe(snapshot(0, [agent, process(101, parent: 100)]))
            agent.runtime = nil; agent.program = program
            for second in [5.0, 300] {
                let activity = tracker.observe(snapshot(second, [agent, process(101, parent: 100)]))
                XCTAssertEqual(activity.sessions.count, stays ? 1 : 0, "\(String(describing: program))"); XCTAssertTrue(activity.leftovers.isEmpty)
            }
            let left = tracker.observe(snapshot(605, [agent, process(101, parent: 100)])).leftovers
            XCTAssertEqual(left.map { pids($0.processes) }, stays ? [] : [[100, 101]], "\(String(describing: program))")
        }
    }
    func testSettingTheClockAheadLeavesNothingOver() {
        var tracker = AgentTracker(); let server = process(101)
        /// `passed` seconds after the start, with the Mac's clock `ahead`.
        func sample(_ passed: Double, ahead: Double = 0, _ processes: [ProcessSample]) -> Snapshot { var value = snapshot(passed + ahead, processes); value.steadyTime = 50_000 + passed; return value }
        _ = tracker.observe(sample(0, [claude(100), process(101, parent: 100)])); _ = tracker.observe(sample(5, [server]))
        XCTAssertTrue(tracker.observe(sample(10, ahead: 660, [server])).leftovers.isEmpty, "Eleven minutes by the clock, five seconds in fact")
        XCTAssertTrue(tracker.observe(sample(600, ahead: -3600, [server])).leftovers.isEmpty)
        XCTAssertEqual(tracker.observe(sample(605, ahead: -3600, [server])).leftovers.count, 1)
    }
    func testAFailedReadingEndsNothingAndResetForgetsEverything() {
        var tracker = AgentTracker()
        _ = tracker.observe(snapshot(0, [claude(100), process(101, parent: 100)]))
        _ = tracker.observe(snapshot(5, [], .unavailable))
        XCTAssertEqual(tracker.observe(snapshot(10, [claude(100), process(101)])).sessions.map { pids($0.processes) }, [[100, 101]])
        tracker.reset()
        XCTAssertTrue(tracker.observe(snapshot(700, [process(101)])).leftovers.isEmpty)
    }
    func testADesktopAppIsNotItsCommandLineTool() {
        for path in ["/Applications/Claude.app/Contents/MacOS/Claude", "/Applications/Codex.app/Contents/MacOS/Codex", "/Applications/Copilot.app/Contents/MacOS/Copilot"] {
            XCTAssertNil(Sampler.runtime(path), path)
        }
        for (path, tool) in [("/Users/me/.local/share/claude/versions/bundles/2.1.358@ab12/claude.app/Contents/MacOS/claude", AgentTool.claudeCode),
                             ("/Users/me/.local/share/claude/versions/2.1.358", .claudeCode), ("/Users/me/.codex/packages/standalone/releases/0.180.0/bin/codex", .codex),
                             ("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", .codex), ("/Users/me/.local/bin/agy", .antigravity),
                             ("/opt/homebrew/bin/copilot", .copilot), ("/Users/me/.opencode/bin/opencode", .opencode)] {
            XCTAssertEqual(AgentTool(runtime: Sampler.runtime(path)), tool, path)
        }
        for path in ["/usr/local/bin/node", "/usr/bin/swift", "/Applications/Claude.app/Contents/Helpers/chrome-native-host"] { XCTAssertNil(AgentTool(runtime: Sampler.runtime(path)), path) }
    }
    func testMemoryHoldersCountEachProcessOnceAndHonorExclusions() {
        func sized(_ value: ProcessSample, _ bytes: UInt64, app: String, name: String) -> ProcessSample { var value = value; value.memoryBytes = bytes; value.applicationID = app; value.applicationName = name; return value }
        let vm = "executable:/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
        let all = [sized(claude(100), 200, app: "tool:claude", name: "claude"), sized(process(101, parent: 100, project: "/work/secret"), 300, app: "node", name: "node"),
                   sized(process(300), 50, app: "node", name: "node"), sized(process(400), 7000, app: vm, name: "com.apple.Virtualization.VirtualMachine"), sized(claude(200, project: "/work/api"), 100, app: "tool:claude", name: "claude")]
        var tracker = AgentTracker(); let sample = snapshot(0, all), sessions = tracker.observe(sample).sessions, groups = ResourceGroup.applications(sample)
        let holders = MemoryHolder.largest(9, applications: groups, sessions: sessions)
        XCTAssertEqual(holders.map(\.kind), [.virtualMachine(vm), .agents(count: 2), .application("node")]); XCTAssertEqual(holders.map(\.memoryBytes), [7000, 600, 50])
        XCTAssertEqual(holders.reduce(0) { $0 + $1.memoryBytes }, all.reduce(0) { $0 + ($1.memoryBytes ?? 0) })
        XCTAssertEqual(MemoryHolder.largest(1, applications: groups, sessions: sessions).count, 1)
        let permitted = MemoryHolder.largest(9, applications: groups, sessions: sessions) { $0.projectPath == "/work/secret" || $0.applicationID == vm }
        XCTAssertEqual(permitted.map(\.memoryBytes), [300, 50], "The excluded server and virtual machine are left out")
        XCTAssertTrue(MemoryHolder.largest(9, applications: groups, sessions: sessions) { _ in true }.isEmpty)
    }
    func testAPressureAlertNamesTheLargestHoldersButNeverAnExcludedApp() async {
        let engine = AlertEngine(); var settings = AlertSettings(); settings.excludedApplications = ["executable:/fixture/301"]; await engine.updateSettings(settings)
        var events: [AlertEvent] = []
        for second in stride(from: 0.0, through: 60, by: 5) {
            var sample = snapshot(second, [process(300, memory: 5_000_000_000), process(301, memory: 9_000_000_000)]); sample.system.memory.pressure = .critical
            events += await engine.evaluate(sample)
        }
        XCTAssertEqual(events.map(\.category), [.memoryPressure])
        XCTAssertTrue(events[0].detail.contains("Largest in memory: p300 "), events[0].detail); XCTAssertFalse(events[0].detail.contains("p301"))
    }
}

final class AgentQuietTests: XCTestCase, @unchecked Sendable {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private func process(_ pid: Int32, parent: Int32 = 1, agent: Bool = false, cpu: Double? = 0.2, folder: String? = nil, project: String? = "/work/site") -> ProcessSample {
        ProcessSample(identity: .init(bootID: "fixture", pid: pid, uid: 501, startSeconds: UInt64(1000 + pid), startMicroseconds: 0), parentPID: parent, executable: "/fixture/\(pid)", name: "p\(pid)",
                      runtime: agent ? "Claude Code CLI" : nil, cpuPercent: cpu, memoryBytes: 100, memoryMethod: .footprint, workingDirectory: folder, projectPath: project,
                      applicationID: "executable:/fixture/\(pid)", applicationName: "p\(pid)", groupingReason: "fixture")
    }
    private func observe(_ tracker: inout AgentTracker, _ seconds: Double, _ processes: [ProcessSample], unread: [Int32: Int32]? = nil, _ availability: Availability = .available) -> AgentSession? {
        var snapshot = Snapshot(timestamp: base.addingTimeInterval(seconds), processes: processes, cadence: 5, expectedCadence: 5, availability: availability)
        snapshot.unreadParents = unread
        return tracker.observe(snapshot).sessions.first
    }
    func testQuietCountsFromTheFirstLowReadingAndWorkEndsIt() {
        var tracker = AgentTracker()
        func agent(_ cpu: Double) -> [ProcessSample] { [process(100, agent: true, cpu: cpu / 2), process(101, parent: 100, cpu: cpu / 2)] }
        XCTAssertNil(observe(&tracker, 0, agent(1.2))?.quietSince, "1.2% together, though each is below 1%")
        XCTAssertEqual(observe(&tracker, 5, agent(0.4))?.quietSince, base.addingTimeInterval(5))
        XCTAssertEqual(observe(&tracker, 10, agent(6))?.quietSince, base.addingTimeInterval(5), "An idle agent's own blip is not work")
        XCTAssertNil(observe(&tracker, 15, agent(30))?.quietSince); XCTAssertEqual(observe(&tracker, 20, agent(0.4))?.quietSince, base.addingTimeInterval(20))
    }
    func testAnAgentWaitingForItsModelIsNeverQuietForLong() {
        for (cpu, stays) in [(0.4, true), (0.95, true), (1.2, false), (2.0, false)] {
            var tracker = AgentTracker(); _ = observe(&tracker, 0, [process(100, agent: true, cpu: 0)])
            var longest = 0.0
            for step in 1...120 {
                let now = Double(step) * 5
                if let since = observe(&tracker, now, [process(100, agent: true, cpu: cpu)])?.quietSince { longest = max(longest, base.addingTimeInterval(now).timeIntervalSince(since)) }
            }
            XCTAssertEqual(longest == 600, stays, "\(cpu)%: \(longest) s"); if !stays { XCTAssertLessThanOrEqual(longest, 60, "\(cpu)%") }
        }
    }
    func testBlipsAMinuteApartDoNotAddUp() {
        var tracker = AgentTracker(); _ = observe(&tracker, 0, [process(100, agent: true)])
        for step in 1...240 { XCTAssertEqual(observe(&tracker, Double(step) * 5, [process(100, agent: true, cpu: step % 13 == 0 ? 8 : 0.2)])?.quietSince, base, "\(step)") }
    }
    func testQuietIsNeverClaimedForTimeNobodyMeasured() {
        let idle = [process(100, agent: true)]
        var tracker = AgentTracker(); _ = observe(&tracker, 0, idle)
        XCTAssertEqual(observe(&tracker, 3600, idle)?.quietSince, base.addingTimeInterval(3600), "The Mac slept for an hour")
        XCTAssertEqual(observe(&tracker, 60, idle)?.quietSince, base.addingTimeInterval(60), "The clock was set back")
        XCTAssertNil(observe(&tracker, 65, [process(100, agent: true, cpu: nil)])?.quietSince, "No reading")
        XCTAssertEqual(observe(&tracker, 70, idle)?.quietSince, base.addingTimeInterval(70))
        XCTAssertNil(observe(&tracker, 75, [], .unavailable)); XCTAssertEqual(observe(&tracker, 80, idle)?.quietSince, base.addingTimeInterval(70), "One failed sample is not work")
        XCTAssertNil(observe(&tracker, 85, idle, unread: [900: 100])?.quietSince, "What it started may be busy")
    }
    func testQuietStartsAgainWhenTheClockIsSet() {
        var tracker = AgentTracker(); let idle = [process(100, agent: true)]
        func observe(_ passed: Double, ahead: Double) -> Date? {
            var snapshot = Snapshot(timestamp: base.addingTimeInterval(passed + ahead), processes: idle, cadence: 5, expectedCadence: 5, availability: .available); snapshot.steadyTime = 50_000 + passed
            return tracker.observe(snapshot).sessions.first?.quietSince
        }
        _ = observe(0, ahead: 0); XCTAssertEqual(observe(5, ahead: 0), base); XCTAssertEqual(observe(10, ahead: 0.2), base, "macOS corrects its clock a little all the time")
        XCTAssertEqual(observe(15, ahead: 660), base.addingTimeInterval(675)); XCTAssertEqual(observe(20, ahead: 660), base.addingTimeInterval(675))
    }
    func testQuietStartsAgainAfterTheAgentItselfCouldNotBeRead() {
        var tracker = AgentTracker(); let agent = process(100, agent: true), child = process(101, parent: 100)
        _ = observe(&tracker, 0, [agent, child])
        for step in 1...120 {
            var hidden = Snapshot(timestamp: base.addingTimeInterval(Double(step) * 5), processes: [child], cadence: 5, expectedCadence: 5, availability: .available); hidden.unread = [agent.identity]
            XCTAssertTrue(tracker.observe(hidden).sessions.isEmpty)
        }
        XCTAssertEqual(observe(&tracker, 605, [agent, child])?.quietSince, base.addingTimeInterval(605))
    }
    func testUnreadProcessesCountForTheAgentThatStartedThem() {
        var tracker = AgentTracker(); let running = [process(50), process(100, parent: 50, agent: true), process(101, parent: 100)]
        // 900 is under the agent, 901 under 900, 902 under a helper; 903 is another app's, and 904 and 905 only point at each other.
        XCTAssertEqual(observe(&tracker, 0, running, unread: [900: 100, 901: 900, 902: 101, 903: 50, 904: 905, 905: 904])?.unreadCount, 3)
        XCTAssertEqual(observe(&tracker, 5, running)?.unreadCount, 0)
    }
    func testAFolderTellsAgentsInOneProjectApart() {
        func folder(_ path: String?, project: String? = "/work/site") -> String? { AgentSession(tool: .claudeCode, root: process(100, agent: true, folder: path, project: project), processes: []).folder }
        XCTAssertEqual(folder("/work/site/apps/web"), "apps/web"); XCTAssertNil(folder("/work/site")); XCTAssertNil(folder("/work/site-two/apps")); XCTAssertNil(folder(nil)); XCTAssertNil(folder("/work/site/apps", project: nil))
    }
}

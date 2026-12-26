import XCTest
import Darwin
@testable import AmidCore

/// Drives the real preview and confirm with a fake macOS: every guard between a confirmation and the signal, in the default suite.
final class StopConfirmationTests: XCTestCase, @unchecked Sendable {
    private final class FakeMac: @unchecked Sendable {
        private let lock = NSLock()
        private var _signals: [Int32] = [], _boundaries: [[String]] = []
        private var _snapshot = Snapshot.empty, _path: String?, _hash: String? = String(repeating: "a", count: 40)
        private var _state = ActionController.TokenState.alive, _gone = TargetValidation.alreadyExited, _signalResult: Int32 = 0, _token = true
        private var _offset: TimeInterval = 0, _elapsed: TimeInterval = 0, _afterSignal: (@Sendable (FakeMac) -> Void)?
        private func access<T>(_ body: () -> T) -> T { lock.withLock(body) }
        var signals: [Int32] { access { _signals } }
        var boundaries: [[String]] { access { _boundaries } }
        var snapshot: Snapshot { get { access { _snapshot } } set { access { _snapshot = newValue } } }
        var path: String? { get { access { _path } } set { access { _path = newValue } } }
        var hash: String? { get { access { _hash } } set { access { _hash = newValue } } }
        var state: ActionController.TokenState { get { access { _state } } set { access { _state = newValue } } }
        var gone: TargetValidation { get { access { _gone } } set { access { _gone = newValue } } }
        var signalResult: Int32 { get { access { _signalResult } } set { access { _signalResult = newValue } } }
        var hasToken: Bool { get { access { _token } } set { access { _token = newValue } } }
        /// Time that really passed, whatever the clock says.
        var elapsed: TimeInterval { get { access { _elapsed } } set { access { _elapsed = newValue } } }
        var clockOffset: TimeInterval { get { access { _offset } } set { access { _offset = newValue } } }
        var afterSignal: (@Sendable (FakeMac) -> Void)? { get { access { _afterSignal } } set { access { _afterSignal = newValue } } }
        func edit(_ change: (inout ProcessSample) -> Void) { access { change(&_snapshot.processes[0]) } }
        var system: StopSystem {
            StopSystem(sample: { boundaries in
                           self.access { self._boundaries.append(boundaries); var value = self._snapshot; value.timestamp = Date().addingTimeInterval(self._offset); return value }
                       }, reset: {}, auditToken: { _ in self.hasToken ? audit_token_t() : nil }, tokenState: { _ in self.state }, tokenPath: { _ in self.path },
                       goneValidation: { _ in self.gone }, runningCodeDirectoryHash: { _ in self.hash }, matchesRunningCode: { _, hash in self.hash == hash },
                       signal: { _, signal in
                           self.access { self._signals.append(signal) }
                           if self.signalResult == 0 { self.afterSignal?(self) }
                           return self.signalResult
                       }, verificationWindow: .milliseconds(1), steadyNow: { ContinuousClock.now.advanced(by: .seconds(self.elapsed)) })
        }
    }
    private let node = "/Users/dev/.nvm/versions/node/v22.0.0/bin/node", roots = ["/test"]
    private func process(pid: Int32 = 303, parent: Int32 = 302, port: UInt16? = 5173, seconds: UInt64 = 4) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "boot", pid: pid, uid: getuid(), startSeconds: seconds, startMicroseconds: 2), parentPID: parent,
                      executable: node, name: "node", runtime: "Node.js", workingDirectory: "/test/project/web", projectPath: "/test/project",
                      applicationID: "executable:" + node, applicationName: "node", groupingReason: "fixture",
                      endpoints: port.map { [.init(address: "127.0.0.1", port: $0, family: "IPv4", scope: "Loopback")] } ?? [], portAvailability: .available)
    }
    private func ready() async -> (FakeMac, ActionController, StopPreview) {
        let mac = FakeMac(); mac.path = node
        mac.snapshot = Snapshot(timestamp: Date(), processes: [process()], availability: .available)
        let controller = ActionController(system: mac.system)
        let preview = await controller.preview(process: mac.snapshot.processes[0], snapshot: mac.snapshot, projectBoundaries: roots)
        return (mac, controller, preview)
    }

    func testAConfirmedStopSendsExactlyOneSIGTERMAndTheSameRootsEverywhere() async {
        let (mac, controller, preview) = await ready()
        XCTAssertTrue(preview.canStop, preview.disabledReason); XCTAssertTrue(preview.requiresDevelopmentConfirmation)
        mac.afterSignal = { $0.state = .gone; $0.snapshot.processes = [] }
        let result = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
        XCTAssertEqual(mac.signals, [SIGTERM]); XCTAssertEqual(result.signalsSent, 1); XCTAssertTrue(result.message.contains("exited"), result.message)
        XCTAssertGreaterThanOrEqual(mac.boundaries.count, 3); XCTAssertTrue(mac.boundaries.allSatisfy { $0 == roots }, "Preview, confirm and verification derive the project the same way")
        let again = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
        XCTAssertEqual(mac.signals, [SIGTERM], "A preview is used once"); XCTAssertEqual(again.signalsSent, 0)
    }

    func testEveryChangedFactRefusesWithoutASignal() async {
        let cases: [(String, @Sendable (FakeMac) -> Void)] = [
            ("exited", { $0.state = .gone; $0.gone = .alreadyExited }),
            ("another program", { $0.state = .gone; $0.gone = .programChanged }),
            ("unreadable incarnation", { $0.state = .gone; $0.gone = .stale }),
            ("reused PID", { mac in mac.edit { $0.identity.startSeconds += 1 } }),
            ("left the sample", { $0.snapshot.processes = [] }),
            ("executable", { mac in mac.edit { $0.executable = "/other/node" } }),
            ("parent", { mac in mac.edit { $0.parentPID = 9 } }),
            ("runtime", { mac in mac.edit { $0.runtime = "Python" } }),
            ("working directory", { mac in mac.edit { $0.workingDirectory = "/test/project" } }),
            ("project", { mac in mac.edit { $0.projectPath = "/test" } }),
            ("no project", { mac in mac.edit { $0.projectPath = nil } }),
            ("endpoint", { mac in mac.edit { $0.endpoints[0].port = 1 } }),
            ("port coverage", { mac in mac.edit { $0.portAvailability = .denied } }),
            ("shared port", { mac in mac.snapshot.processes.append(self.process(pid: 404, parent: 1)) }),
            ("new child", { mac in mac.snapshot.processes.append(self.process(pid: 404, parent: 303, port: nil)) }),
            ("sample unavailable", { $0.snapshot.availability = .unavailable }),
            ("preview expired", { $0.clockOffset = 121 }),
            ("clock moved back", { $0.clockOffset = -60 }),
            ("preview expired behind a changed clock", { $0.elapsed = 121 }),
            ("token path", { $0.path = "/other/node" }),
            ("token path unreadable", { $0.path = nil }),
            ("running code", { $0.hash = String(repeating: "b", count: 40) })
        ]
        for (name, change) in cases {
            let (mac, controller, preview) = await ready()
            XCTAssertTrue(preview.canStop, name)
            change(mac)
            let result = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
            XCTAssertEqual(mac.signals, [], name); XCTAssertEqual(result.signalsSent, 0, name); XCTAssertFalse(result.message.isEmpty, name)
            // The refused preview cannot be used again, even once everything looks right.
            mac.state = .alive; mac.path = node; mac.hash = String(repeating: "a", count: 40); mac.clockOffset = 0
            mac.snapshot = Snapshot(timestamp: Date(), processes: [process()], availability: .available)
            _ = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
            XCTAssertEqual(mac.signals, [], name + " (second try)")
        }
    }

    func testAServerAnEndedAgentLeftCanBeStoppedOnlyWhenAmidSawTheAgentStartIt() async {
        for leftByAgent in [true, false] {
            let mac = FakeMac(); mac.path = node; mac.snapshot = Snapshot(timestamp: Date(), processes: [process(parent: 1)], availability: .available)
            mac.afterSignal = { $0.state = .gone; $0.snapshot.processes = [] }
            let controller = ActionController(system: mac.system)
            let preview = await controller.preview(process: mac.snapshot.processes[0], snapshot: mac.snapshot, projectBoundaries: roots, leftByAgent: leftByAgent)
            XCTAssertEqual(preview.canStop, leftByAgent, preview.disabledReason)
            let result = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
            XCTAssertEqual(mac.signals, leftByAgent ? [SIGTERM] : []); XCTAssertEqual(result.signalsSent, leftByAgent ? 1 : 0)
        }
        // Reviewed under its shell and adopted by macOS before the answer: what was reviewed is no longer what is there.
        let (mac, controller, preview) = await ready(); mac.edit { $0.parentPID = 1 }
        _ = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true); XCTAssertEqual(mac.signals, [])
    }

    func testAnswersResetsAndForgeriesRefuseWithoutASignal() async {
        for (confirmed, declared) in [(false, true), (true, false), (false, false)] {
            let (mac, controller, preview) = await ready()
            _ = await controller.confirm(preview: preview, confirmed: confirmed, developmentConfirmed: declared)
            XCTAssertEqual(mac.signals, [])
        }
        let (mac, controller, preview) = await ready()
        await controller.resetObservation()
        _ = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
        XCTAssertEqual(mac.signals, [], "Lock, sleep, pause, Clear or new project roots since the preview")
        let (other, late, second) = await ready()
        await late.setBeforeDispatchForTesting { [weak late] in await late?.resetObservation() }
        _ = await late.confirm(preview: second, confirmed: true, developmentConfirmed: true)
        XCTAssertEqual(other.signals, [], "A reset in the last moment before dispatch")
        let forged = StopPreview(process: process(), descendants: [], createdAt: Date(), disabledReason: "", canStop: true, operationID: UUID())
        _ = await late.confirm(preview: forged, confirmed: true, developmentConfirmed: true)
        XCTAssertEqual(other.signals, [])
    }

    func testARejectedSignalIsNeverRetried() async {
        for code in [ESRCH, EPERM] {
            let (mac, controller, preview) = await ready()
            mac.signalResult = code
            let result = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
            XCTAssertEqual(mac.signals, [SIGTERM]); XCTAssertEqual(result.signalsSent, 0)
        }
    }

    func testPreviewIsReadOnlyWhenAnythingCannotBeVerified() async {
        let changes: [(String, (FakeMac) -> Void)] = [
            ("no token", { $0.hasToken = false }), ("token path", { $0.path = "/other" }), ("no running code", { $0.hash = nil }),
            ("changed project", { mac in mac.edit { $0.projectPath = "/other" } }), ("exited", { $0.snapshot.processes = [] })
        ]
        for (name, change) in changes {
            let mac = FakeMac(); mac.path = node
            let sampled = Snapshot(timestamp: Date(), processes: [process()], availability: .available)
            mac.snapshot = sampled; change(mac)
            let controller = ActionController(system: mac.system)
            let preview = await controller.preview(process: sampled.processes[0], snapshot: sampled, projectBoundaries: roots)
            XCTAssertFalse(preview.canStop, name); XCTAssertNil(preview.operationID, name)
            XCTAssertFalse(preview.disabledReason.contains("Changed"), "A sentence, not a code name: \(preview.disabledReason)")
            _ = await controller.confirm(preview: preview, confirmed: true, developmentConfirmed: true)
            XCTAssertEqual(mac.signals, [], name)
        }
    }

    func testTheWholeDiskIsNeverAProjectRoot() {
        XCTAssertNil(ProjectAttribution.root(for: "/usr/share/man", boundaries: ["/"]))
        XCTAssertEqual(ProjectAttribution.root(for: "/usr/share/man", boundaries: ["/", "/usr/share"]), "/usr/share")
    }
}

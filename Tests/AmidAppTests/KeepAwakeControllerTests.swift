import XCTest
@testable import AmidCore
@testable import AmidApp

@MainActor
private final class FakeHold: PowerAssertionHolding {
    var next: PowerHoldResult = .held, lengths: [TimeInterval] = [], displays: [Bool] = [], releases = 0
    func hold(for seconds: TimeInterval, display: Bool) -> PowerHoldResult { lengths.append(seconds); displays.append(display); return next }
    func release() { releases += 1 }
}

@MainActor
final class KeepAwakeControllerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private var now = Date(), power = PowerReading(onBattery: true, batteryPercent: 80, heat: .nominal, hasBattery: true)
    /// Moves the clock without time passing.
    private var clockChange: TimeInterval = 0
    private func controller(_ hold: FakeHold) -> KeepAwakeController {
        now = base; return KeepAwakeController(holder: hold, reading: { self.power }, clock: { self.now.addingTimeInterval(self.clockChange) }, steadyClock: { self.now.timeIntervalSince(self.base) })
    }

    func testAHoldIsRenewedInShortStepsAndDroppedAtTheEnd() {
        let hold = FakeHold(), awake = controller(hold)
        awake.start(until: base.addingTimeInterval(700), batteryFloor: 20)
        XCTAssertEqual(hold.lengths, [600]); XCTAssertEqual(awake.session?.endsAt, base.addingTimeInterval(700))
        now = base.addingTimeInterval(300); awake.check(); XCTAssertEqual(hold.lengths, [600, 400], "Never held past the end")
        now = base.addingTimeInterval(700); awake.check()
        XCTAssertNil(awake.session); XCTAssertEqual(awake.lastEnd, .timeReached); XCTAssertEqual(hold.releases, 1)
        awake.check(); awake.stop(); XCTAssertEqual(hold.lengths.count, 2); XCTAssertEqual(awake.lastEnd, .timeReached, "Stopping an ended session changes nothing")
    }
    func testItIsNeverShownAsAwakeWhenMacOSRefuses() {
        let hold = FakeHold(), awake = controller(hold); hold.next = .refused
        awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        XCTAssertNil(awake.session); XCTAssertEqual(awake.lastEnd, .refused)
        hold.next = .held; awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        XCTAssertNotNil(awake.session); XCTAssertNil(awake.lastEnd); XCTAssertFalse(awake.interrupted)
        hold.next = .retaken; awake.check(); XCTAssertTrue(awake.interrupted); XCTAssertNotNil(awake.session)
        awake.stop(); XCTAssertEqual(awake.lastEnd, .stopped)
    }
    func testTheChosenBatteryFloorEndsIt() {
        let hold = FakeHold(), awake = controller(hold)
        awake.start(until: base.addingTimeInterval(3600), batteryFloor: 40)
        power.batteryPercent = 41; awake.check(); XCTAssertNotNil(awake.session)
        power.batteryPercent = 40; awake.check(); XCTAssertEqual(awake.lastEnd, .lowBattery(percent: 40)); XCTAssertEqual(hold.releases, 1)
        awake.start(until: base.addingTimeInterval(3600), batteryFloor: 40)
        XCTAssertNil(awake.session, "It does not start below the floor either"); XCTAssertEqual(hold.lengths.count, 2)
    }
    func testAClockSetBackDoesNotKeepTheMacAwakeLonger() {
        let hold = FakeHold(), awake = controller(hold); awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        clockChange = -7200; now = base.addingTimeInterval(3500); awake.check(); XCTAssertEqual(hold.lengths.last, 100)
        XCTAssertEqual(awake.endsAt, base.addingTimeInterval(-3600), "It shows the end it will really have")
        clockChange = 0; now = base.addingTimeInterval(3550); awake.check()
        XCTAssertNotNil(awake.session, "Correcting the clock again does not end it early"); XCTAssertEqual(awake.endsAt, base.addingTimeInterval(3600)); clockChange = -7200
        now = base.addingTimeInterval(3600); awake.check(); XCTAssertEqual(awake.lastEnd, .timeReached)
    }
    func testANewEndTimeDoesNotForgetHowLongTheMacHasBeenHot() {
        let hold = FakeHold(), awake = controller(hold); power = .init(onBattery: true, batteryPercent: 90, heat: .serious, hasBattery: true)
        awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        now = base.addingTimeInterval(540); awake.start(until: base.addingTimeInterval(7200), batteryFloor: 20); XCTAssertNotNil(awake.session)
        now = base.addingTimeInterval(599); awake.check(); XCTAssertNotNil(awake.session)
        now = base.addingTimeInterval(600); awake.check(); XCTAssertEqual(awake.lastEnd, .heat)
        awake.start(until: base.addingTimeInterval(7200), batteryFloor: 20); XCTAssertNotNil(awake.session, "A later session starts counting again")
    }
    func testIndefinitelyRunsForDaysAndEverySafetyRuleStillEndsIt() {
        let day: TimeInterval = 86_400
        func running() -> (KeepAwakeController, FakeHold) {
            power = .init(onBattery: false, batteryPercent: 80, heat: .nominal, hasBattery: true); clockChange = 0
            let hold = FakeHold(), awake = controller(hold); awake.start(.indefinitely, batteryFloor: 20)
            now = base.addingTimeInterval(9 * day); clockChange = 30 * day; awake.check()
            XCTAssertNotNil(awake.session); XCTAssertNil(awake.endsAt); XCTAssertEqual(awake.choice, .indefinitely); XCTAssertEqual(hold.lengths, [600, 600], "Still held in short steps")
            return (awake, hold)
        }
        var (awake, hold) = running(); power.onBattery = true; power.batteryPercent = 20; awake.check(); XCTAssertEqual(awake.lastEnd, .lowBattery(percent: 20)); XCTAssertEqual(hold.releases, 1)
        (awake, hold) = running(); power.heat = .critical; awake.check(); XCTAssertEqual(awake.lastEnd, .heat); XCTAssertEqual(hold.releases, 1)
        (awake, hold) = running(); power = .init(onBattery: nil, batteryPercent: nil, heat: nil, hasBattery: true); awake.check(); now += 300; awake.check(); XCTAssertEqual(awake.lastEnd, .noPowerReading)
        (awake, hold) = running(); awake.macWillSleep(); XCTAssertEqual(awake.lastEnd, .slept)
        (awake, hold) = running(); awake.stop(); XCTAssertEqual(awake.lastEnd, .stopped); XCTAssertEqual(hold.releases, 1)
    }
    func testTheDisplayIsHeldOnlyWhenAskedAndCanChangeDuringASession() {
        let hold = FakeHold(), awake = controller(hold); awake.start(.twoHours, batteryFloor: 20); awake.update(batteryFloor: 20, display: true); awake.update(batteryFloor: 20, display: false); XCTAssertEqual(hold.displays, [false, true, false])
        awake.stop(); awake.update(batteryFloor: 20, display: true); XCTAssertEqual(hold.displays.count, 3, "Changing it never starts a session")
        // Both at once: 35% is under the old level and over the new one.
        power = .init(onBattery: true, batteryPercent: 50, heat: .nominal, hasBattery: true); let model = AppModel(arguments: ["Amid"], keepAwake: awake); model.settings.keepAwakeBatteryFloor = 40; model.settings.keepAwakeDisplay = true
        model.startKeepAwake(.twoHours); let checks = hold.displays.count; power.batteryPercent = 35; var both = model.settings; both.keepAwakeBatteryFloor = 20; both.keepAwakeDisplay = false; model.settings = both
        XCTAssertNotNil(awake.session); XCTAssertEqual(hold.displays.count, checks + 1); XCTAssertEqual(hold.displays.last, false); awake.stop(); power = .init(onBattery: false, batteryPercent: nil, heat: .nominal, hasBattery: false)
        awake.start(until: base.addingTimeInterval(60), batteryFloor: 20, display: true); XCTAssertEqual(hold.displays.last, true)
    }
    func testAnHourIsAddedToTheEndTimeAndTheDisplayChoiceIsKept() {
        let hold = FakeHold(), awake = KeepAwakeController(holder: hold, reading: { self.power }), model = AppModel(arguments: ["Amid"], keepAwake: awake)
        model.setKeepAwakeDisplay(true); XCTAssertTrue(hold.displays.isEmpty)
        model.startKeepAwake(.halfHour); let end = awake.endsAt!
        model.extendKeepAwake(); XCTAssertEqual(awake.endsAt, end.addingTimeInterval(3600)); XCTAssertNil(awake.choice); XCTAssertEqual(hold.displays, [true, true])
        model.startKeepAwake(.indefinitely); model.extendKeepAwake(); XCTAssertNotNil(awake.session); XCTAssertNil(awake.endsAt, "Nothing to add to")
        model.startKeepAwake(untilTimeOf: Date().addingTimeInterval(-3600)); let left = awake.endsAt!.timeIntervalSinceNow
        XCTAssertGreaterThan(left, 21 * 3600, "A time that has passed today means tomorrow"); XCTAssertLessThanOrEqual(left, 24 * 3600); awake.stop()
    }
    func testItEndsBeforeMacOSIsToldAmidIsReadyToSleep() {
        let hold = FakeHold(), awake = controller(hold), model = AppModel(arguments: ["Amid"], keepAwake: awake)
        model.settings.paused = true; model.installLifecycleObservers(); awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(awake.lastEnd, .slept); XCTAssertEqual(hold.releases, 1)
    }
    func testPuttingTheMacToSleepEndsIt() async {
        let hold = FakeHold(), awake = controller(hold), model = AppModel(arguments: ["Amid"], keepAwake: awake)
        awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        await model.setSuspension("screen", enabled: true); XCTAssertNotNil(awake.session, "Locking does not end it")
        await model.setSuspension("sleep", enabled: true); XCTAssertNil(awake.session); XCTAssertEqual(awake.lastEnd, .slept); XCTAssertEqual(hold.releases, 1)
    }
    func testANewSessionIsNotCalledInterruptedForTheOldOnesHold() {
        let hold = FakeHold(), awake = controller(hold); awake.start(until: base.addingTimeInterval(3600), batteryFloor: 20)
        hold.next = .retaken; awake.start(until: base.addingTimeInterval(7200), batteryFloor: 20); XCTAssertFalse(awake.interrupted)
        awake.check(); XCTAssertTrue(awake.interrupted)
    }
    func testItsOwnTimerEndsIt() async throws {
        let hold = FakeHold(), awake = KeepAwakeController(holder: hold, reading: { self.power })
        awake.start(until: Date().addingTimeInterval(0.6), batteryFloor: 20); XCTAssertNotNil(awake.session)
        for _ in 0..<60 where awake.session != nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(awake.lastEnd, .timeReached)
    }
    func testLockingForgetsAgentsOnlyWithoutSavedHistoryAndClearAlwaysDoes() async throws {
        let agent = ProcessSample(identity: .init(bootID: "b", pid: 9, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/x/claude", name: "claude", runtime: "Claude Code CLI",
                                  applicationID: "x", applicationName: "claude", groupingReason: "fixture")
        var server = agent; server.identity.pid = 10; server.runtime = nil; server.parentPID = 9
        func remembers(_ model: AppModel) -> Bool {
            // Without its agent, the server is known only if the tracker still remembers who started it.
            server.parentPID = 1; var tracker = model.agentTracker
            _ = tracker.observe(Snapshot(timestamp: base.addingTimeInterval(5), processes: [server], cadence: 5, expectedCadence: 5, availability: .available))
            return !tracker.observe(Snapshot(timestamp: base.addingTimeInterval(700), processes: [server], cadence: 5, expectedCadence: 5, availability: .available)).leftovers.isEmpty
        }
        for (retention, kept) in [(HistoryRetention.week, true), (.off, false)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-agents-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }
            let model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), arguments: ["Amid"])
            model.settings.retention = retention; await model.saveSettings()
            server.parentPID = 9
            _ = model.agentTracker.observe(Snapshot(timestamp: base, processes: [agent, server], cadence: 5, expectedCadence: 5, availability: .available))
            XCTAssertTrue(remembers(model))
            await model.setSuspension("screen", enabled: true)
            XCTAssertEqual(remembers(model), kept, "\(retention)"); XCTAssertTrue(model.agents.sessions.isEmpty)
            await model.clearHistory(); XCTAssertFalse(remembers(model))
        }
    }
}

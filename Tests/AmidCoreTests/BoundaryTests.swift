import XCTest
import CryptoKit
@testable import AmidCore

/// Where two correct parts disagreed: settings and records, the wall clock and time passed, what ended and what could not be read.
final class BoundaryTests: XCTestCase, @unchecked Sendable {
    private final class Keys: HistoryKeyProvider, @unchecked Sendable {
        private let inner = EphemeralHistoryKeyProvider(), lock = NSLock(); private var refusal: OSStatus?, readsLeft = 0
        /// Refuses at once, or after `reads` more.
        func refuse(_ status: OSStatus?, after reads: Int = 0) { lock.withLock { refusal = status; readsLeft = reads } }
        func key() throws -> SymmetricKey { try existingKey() }
        func existingKey() throws -> SymmetricKey {
            try lock.withLock { if let refusal { guard readsLeft > 0 else { throw HistoryStorageError.keychain(refusal) }; readsLeft -= 1 } }
            return try inner.key()
        }
    }
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock(); private var full = false
        func setFull(_ value: Bool) { lock.withLock { full = value } }
        func observe(_ stage: HistoryCommitStage) throws { if lock.withLock({ full }) { throw CocoaError(.fileWriteOutOfSpace) } }
    }
    /// The Mac's clock, `ahead` of the time that has really passed.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock(), start = Date(); private var passed = 0.0, ahead = 0.0, boot = "boot"
        func pass(_ seconds: Double) { lock.withLock { passed += seconds } }
        func setAhead(_ seconds: Double) { lock.withLock { ahead = seconds } }
        func restart() { lock.withLock { boot = "another" } }
        var now: Date { lock.withLock { start.addingTimeInterval(passed + ahead) } }
        func read() -> ClockWatch.Reading { lock.withLock { .init(wall: start.addingTimeInterval(passed + ahead), steady: 1000 + passed, boot: boot) } }
    }
    private var directory = URL(fileURLWithPath: "/")
    private let keys = Keys()
    override func setUp() { directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-boundary-" + UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func minute(_ ago: Double) -> Date { Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 - ago * 60) }
    private func process(_ pid: Int32, _ app: String = "Editor", parent: Int32 = 1, project: String? = nil, runtime: String? = nil, cpu: Double = 10) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "b", pid: pid, uid: 501, startSeconds: 1000 + UInt64(pid), startMicroseconds: 0), parentPID: parent, executable: "/x/\(app)", name: app, runtime: runtime,
                      cpuPercent: cpu, memoryBytes: 1 << 20, memoryMethod: .footprint, projectPath: project, applicationID: "bundle:/Applications/\(app).app", applicationName: app, groupingReason: "fixture", portAvailability: .available)
    }
    private func snapshot(_ time: Date, _ processes: [ProcessSample], cadence: Double = 5, system cpu: Double = 10) -> Snapshot {
        var value = Snapshot(timestamp: time, processes: processes, cadence: cadence, expectedCadence: cadence, availability: .available)
        value.system.cpuPercent = cpu; value.system.logicalCPUCount = 8
        return value
    }
    private func alert(_ app: String = "Editor", category: AlertCategory = .appCPU, startedAt: Date = Date(), updatedAt: Date? = nil) -> AlertEvent {
        AlertEvent(id: UUID(), category: category, entityID: "bundle:/Applications/\(app).app", title: "Fixture", detail: "Synthetic", startedAt: startedAt, updatedAt: updatedAt ?? startedAt, notificationEligible: true)
    }
    private func reload() async -> HistoryState { let store = HistoryStore(directory: directory, keyProvider: keys); await store.load(); return await store.state() }

    // MARK: History off
    func testNothingRecordedWhileHistoryIsOffIsSavedOnceItIsOn() async {
        let store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .off))
        let before = alert(); let shown = await store.recordAlerts([before]); XCTAssertEqual(shown.count, 1, "Still shown while Off")
        await store.recordAction(.init(operation: "gracefulStop", result: "Done", targetID: "fixture"))
        await store.updateSettings(.init(retention: .week))
        // Measured before the change, delivered after it; and one that had been building up since before it.
        var update = before; update.updatedAt = Date()
        let late = await store.recordAlerts([update, alert(startedAt: Date().addingTimeInterval(-60), updatedAt: Date())]); XCTAssertTrue(late.isEmpty)
        let since = await store.recordAlerts([alert()]); XCTAssertEqual(since.count, 1)
        await store.flush()
        let saved = await reload(); XCTAssertEqual(saved.alerts.map(\.id), since.map(\.id)); XCTAssertTrue(saved.actions.isEmpty)
    }
    func testWhatTurningHistoryOffDeletedDoesNotComeBack() async {
        let store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .week)); await store.recordAlerts([alert()])
        await store.updateSettings(.init(retention: .off)); await store.updateSettings(.init(retention: .week)); await store.flush()
        let saved = await reload(); XCTAssertTrue(saved.alerts.isEmpty)
    }

    func testTurningHistoryOnCountsOnlyTheTimeSince() async {
        let store = HistoryStore(directory: directory, keyProvider: keys), start = minute(5)
        await store.updateSettings(.init(retention: .off), now: start)
        for step in 0..<3 { await store.ingest(snapshot(start.addingTimeInterval(Double(step) * 10), [process(1)], cadence: 10)) }
        await store.updateSettings(.init(retention: .week), now: start.addingTimeInterval(27))
        await store.ingest(snapshot(start.addingTimeInterval(30), [process(1)], cadence: 10))
        let rows = await store.state().aggregates.filter { $0.entityID == "system" }
        XCTAssertEqual(rows.map(\.observedSeconds), [3])
    }

    // MARK: Clear
    func testClearNeverDeletesThePreferencesItCannotSaveAgain() async {
        let preferences = HistorySettings(retention: .month, aliases: ["a": "Mine"], excludedApplications: ["owned.x"])
        let first = HistoryStore(directory: directory, keyProvider: keys)
        await first.updateSettings(preferences); await first.recordAlerts([alert()]); await first.flush()
        // The Keychain may lock between any two reads.
        for reads in 0...4 {
            let store = HistoryStore(directory: directory, keyProvider: keys); await store.load()
            keys.refuse(errSecInteractionNotAllowed, after: reads); let result = await store.clear(); keys.refuse(nil)
            let saved = await reload(); XCTAssertEqual(saved.settings, preferences, "\(reads) reads"); XCTAssertEqual(saved.alerts.count, result.refused ? 1 : 0, "\(reads) reads")
        }
        let disk = Disk(), store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) }); await store.load()
        disk.setFull(true); await store.clear(); let saved = await reload(); XCTAssertEqual(saved.settings, preferences)
    }
    func testClearRefusesWhileTheKeychainIsLockedAndDeletesNothing() async {
        let preferences = HistorySettings(retention: .month, aliases: ["a": "Mine"], excludedApplications: ["owned.x"])
        for launchedLocked in [true, false] {
            let first = HistoryStore(directory: directory, keyProvider: keys)
            await first.updateSettings(preferences); await first.recordAlerts([alert()]); await first.flush()
            if launchedLocked { keys.refuse(errSecInteractionNotAllowed) }
            let store = HistoryStore(directory: directory, keyProvider: keys); await store.load()
            keys.refuse(errSecInteractionNotAllowed)
            let result = await store.clear(); XCTAssertEqual(result, HistoryClearResult(refused: true))
            keys.refuse(nil)
            var saved = await reload(); XCTAssertEqual(saved.settings, preferences); XCTAssertEqual(saved.alerts.count, 1)
            let retried = await store.clear(); XCTAssertEqual(retried, HistoryClearResult(recovered: launchedLocked ? preferences : nil))
            saved = await reload(); XCTAssertEqual(saved.settings, preferences); XCTAssertTrue(saved.alerts.isEmpty)
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func testStartingOverDeletesPreferencesTooAndAKeyThatIsGoneNeedsNoSecondQuestion() async {
        for status in [errSecInteractionNotAllowed, errSecItemNotFound] {
            let first = HistoryStore(directory: directory, keyProvider: keys)
            await first.updateSettings(.init(retention: .month, excludedApplications: ["owned.x"])); await first.flush()
            keys.refuse(status)
            let store = HistoryStore(directory: directory, keyProvider: keys); await store.load()
            let result = await store.clear(resettingPreferences: status == errSecInteractionNotAllowed); XCTAssertFalse(result.refused)
            let state = await store.metadata(); XCTAssertNil(state.settings.retention); XCTAssertTrue(state.readable)
            let left = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []; XCTAssertEqual(left.filter { $0.hasSuffix(".aesgcm") }, [])
            keys.refuse(nil); try? FileManager.default.removeItem(at: directory)
        }
    }
    func testFlushSaysWhetherTheLatestSettingsReachedTheDisk() async {
        let disk = Disk(), store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        await store.updateSettings(.init(retention: .week)); var saved = await store.flush(); XCTAssertTrue(saved)
        disk.setFull(true)
        // A minute that can't be saved is a gap, not a setting that would come back.
        saved = await store.flush(); XCTAssertTrue(saved)
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.x"])); saved = await store.flush(); XCTAssertFalse(saved)
        disk.setFull(false); saved = await store.flush(); XCTAssertTrue(saved)
    }
    func testOnlyOneCopyHoldsTheHistory() {
        guard case .held(let first) = HistoryLease.claim(in: directory) else { return XCTFail("The first copy gets it") }
        withExtendedLifetime(first) { guard case .taken = HistoryLease.claim(in: directory) else { return XCTFail("The second must not") } }
        guard case .unavailable = HistoryLease.claim(in: URL(fileURLWithPath: "/dev/null/amid")) else { return XCTFail("No folder is not another copy") }
    }
    func testTheHistoryIsFreeAgainOnceACopyIsGone() {
        do { guard case .held = HistoryLease.claim(in: directory) else { return XCTFail("Free") } }
        guard case .held = HistoryLease.claim(in: directory) else { return XCTFail("Free again") }
    }

    // MARK: Exclusions
    func testIncludingAProjectAgainDeletesNothing() async {
        let store = HistoryStore(directory: directory, keyProvider: keys), start = minute(10)
        await store.updateSettings(.init(retention: .week, excludedProjects: ["/w/a"]), now: start)
        for step in 0..<5 { await store.ingest(snapshot(start.addingTimeInterval(Double(step) * 60 + 1), [process(1, project: "/w/b"), process(2, "quietd", project: "/w/a")], cadence: 60)) }
        await store.recordAlerts([alert(), alert(category: .memoryPressure)])
        let before = await store.state()
        let impact = await store.deletionImpact(of: .init(retention: .week)); XCTAssertTrue(impact.isEmpty)
        await store.updateSettings(.init(retention: .week), now: start.addingTimeInterval(400)); await store.flush()
        let after = await reload()
        XCTAssertFalse(before.aggregates.isEmpty); XCTAssertEqual(after.aggregates.count, before.aggregates.count); XCTAssertEqual(after.alerts.count, 2)
    }
    func testAnExcludedAppIsHiddenAtOnceEvenWhenItsHistoryCannotBeDeletedYet() async {
        let disk = Disk(), store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) }), start = minute(10)
        let secret = "bundle:/Applications/Secret.app", both = [process(1, project: "/w/a"), process(2, "Secret", project: "/w/a")]
        await store.updateSettings(.init(retention: .week), now: start)
        for step in 0..<5 { await store.ingest(snapshot(start.addingTimeInterval(Double(step) * 60 + 1), both, cadence: 60)) }
        await store.flush(); disk.setFull(true)
        await store.updateSettings(.init(retention: .week, excludedApplications: [secret]), now: start.addingTimeInterval(290))
        func rows(_ id: String) async -> Int { await store.history(entityID: id, since: start, until: Date()).points.count }
        var shown = await store.entities().map(\.id), hidden = await rows("app:" + secret), project = await rows("project:/w/a"), kept = await rows("app:bundle:/Applications/Editor.app")
        XCTAssertFalse(shown.contains("app:" + secret)); XCTAssertEqual(hidden, 0); XCTAssertEqual(project, 0, "Its total still contains the excluded app"); XCTAssertEqual(kept, 5)
        let diagnostic = await store.state().aggregates; XCTAssertFalse(diagnostic.contains { $0.entityID == "app:" + secret })
        // What is recorded after the change is shown, and saving again deletes only the rest.
        await store.ingest(snapshot(start.addingTimeInterval(295), both, cadence: 5))
        shown = await store.entities().map(\.id); project = await rows("project:/w/a"); XCTAssertTrue(shown.contains("project:/w/a")); XCTAssertEqual(project, 1)
        disk.setFull(false); await store.flush(); let saved = await reload().aggregates
        XCTAssertFalse(saved.contains { $0.entityID == "app:" + secret }); XCTAssertEqual(saved.filter { $0.entityID == "project:/w/a" }.count, 1)
        shown = await store.entities().map(\.id); hidden = await rows("app:" + secret); kept = await rows("app:bundle:/Applications/Editor.app")
        XCTAssertFalse(shown.contains("app:" + secret)); XCTAssertEqual(hidden, 0); XCTAssertEqual(kept, 5)
    }
    func testAnExclusionThatOnlyRemovesAlertsStillAsks() async {
        let store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .week)); await store.recordAlerts([alert(), alert("Other")])
        let impact = await store.deletionImpact(of: .init(retention: .week, excludedApplications: ["bundle:/Applications/Editor.app"]))
        XCTAssertEqual(impact.records, 1); XCTAssertFalse(impact.isEmpty)
        await store.updateSettings(.init(retention: .week, excludedApplications: ["bundle:/Applications/Editor.app"]))
        let left = await store.metadata().alerts.count; XCTAssertEqual(left, 1, "It said what it did")
    }
    func testAnAppInAnExcludedAndAnAllowedProjectKeepsTheAlertItsNotificationIsAbout() async {
        let store = HistoryStore(directory: directory, keyProvider: keys), engine = AlertEngine(settings: .init(enabledRules: [.appCPU], excludedProjects: ["/w/a"])), start = Date()
        await store.updateSettings(.init(retention: .week, excludedProjects: ["/w/a"]), now: start.addingTimeInterval(-1))
        var sent: [AlertEvent] = []
        for step in 0...61 {
            let value = snapshot(start.addingTimeInterval(Double(step) * 5), [process(1, "node", project: "/w/a", cpu: 5), process(2, "node", project: "/w/b", cpu: 400)])
            await store.ingest(value); sent += await store.recordAlerts(engine.evaluate(value)).filter(\.notificationEligible)
        }
        let shown = await store.metadata().alerts
        XCTAssertEqual(sent.count, 1); XCTAssertEqual(shown.map(\.id), sent.map(\.id))
        // One measured before another project was excluded may still contain that project's work.
        await store.updateSettings(.init(retention: .week, excludedProjects: ["/w/a", "/w/b"]), now: start.addingTimeInterval(400))
        let late = await store.recordAlerts([alert("node", startedAt: start.addingTimeInterval(399))]); XCTAssertTrue(late.isEmpty)
        let excluded = await store.metadata().alerts; XCTAssertTrue(excluded.isEmpty)
    }

    // MARK: Time
    func testSavedHistoryExpiresWhilePaused() async {
        let store = HistoryStore(directory: directory, keyProvider: keys), start = minute(3 * 1440)
        await store.updateSettings(.init(retention: .day), now: start)
        for step in 0..<5 { await store.ingest(snapshot(start.addingTimeInterval(Double(step) * 60), [process(1)])) }
        await store.recordAlerts([alert(startedAt: start)])
        await store.updateSettings(.init(retention: .day, paused: true), now: start.addingTimeInterval(301))
        let early = await store.expireRecent(now: start.addingTimeInterval(7200)); _ = early
        var count = await store.metadata().aggregateCount; XCTAssertGreaterThan(count, 0)
        await store.expireRecent(now: Date())
        count = await store.metadata().aggregateCount; XCTAssertEqual(count, 0)
        let saved = await reload(); XCTAssertTrue(saved.aggregates.isEmpty); XCTAssertTrue(saved.alerts.isEmpty)
    }
    private func timed(_ clock: Clock) -> HistoryStore { HistoryStore(directory: directory, keyProvider: keys, commitObserver: { _ in }, clockReading: { clock.read() }) }
    /// Three minutes and an alert, saved an hour ago by this clock.
    private func seeded(_ clock: Clock) async -> HistoryStore {
        let store = timed(clock), start = clock.now
        await store.updateSettings(.init(retention: .week), now: start)
        for step in 0..<4 { await store.ingest(snapshot(start.addingTimeInterval(Double(step) * 60), [process(1)])) }
        await store.recordAlerts([alert(startedAt: start)]); await store.flush(); clock.pass(3600)
        return store
    }
    func testAWrongDateDoesNotDeleteHistory() async {
        let clock = Clock(), store = await seeded(clock), week = 8 * 86_400.0
        func count() async -> Int { await reload().aggregates.count }
        let before = await count(); XCTAssertGreaterThan(before, 0)
        clock.setAhead(week); await store.expireRecent(now: clock.now)
        await store.ingest(snapshot(clock.now, [process(1)])); await store.recordAlerts([alert(startedAt: clock.now)]); await store.flush()
        let impact = await store.deletionImpact(of: .init(retention: .day), now: clock.now); XCTAssertNil(impact.olderThan)
        // Quitting and opening Amid again while the date is still wrong.
        let second = timed(clock); await second.load(); clock.pass(7200); await second.expireRecent(now: clock.now); await second.flush()
        clock.setAhead(0); await second.expireRecent(now: clock.now); await second.flush()
        let kept = await reload(); XCTAssertGreaterThanOrEqual(kept.aggregates.count, before); XCTAssertEqual(kept.alerts.count, 2)
    }
    func testADateCorrectedWhileASampleIsTakenDeletesNothing() async {
        for looksBetween in [false, true] {
            let clock = Clock(), store = await seeded(clock); clock.setAhead(8 * 86_400); await store.expireRecent(now: clock.now); clock.pass(120)
            var late = snapshot(clock.now, [process(1)]); late.steadyTime = clock.read().steady; clock.setAhead(0)
            if looksBetween { clock.pass(1); await store.expireRecent(now: clock.now) }
            await store.ingest(late); let lead = await store.clockLead(at: late); XCTAssertEqual(lead, 8 * 86_400, accuracy: 1); await store.recordAlerts([alert(startedAt: late.timestamp)]); await store.flush()
            let kept = await reload(); XCTAssertGreaterThan(kept.aggregates.count, 1); XCTAssertEqual(kept.alerts.count, 2)
            let now = await store.trustedNow(); XCTAssertEqual(now.date.timeIntervalSince(clock.now), 0, accuracy: 1)
        }
    }
    func testADateSetBackAndCorrectedKeepsNothingTooLong() async {
        let clock = Clock(), store = await seeded(clock); clock.setAhead(-2 * 86_400); await store.expireRecent(now: clock.now); clock.pass(600); clock.setAhead(0)
        let impact = await store.deletionImpact(of: .init(retention: .day), now: clock.now.addingTimeInterval(86_400)); XCTAssertNotNil(impact.olderThan)
        var watch = ClockWatch(.init(wall: Date(timeIntervalSince1970: 1e9), steady: 0, boot: "a")); func lead(_ hours: Double, ahead: Double) -> Double { watch.lead(.init(wall: Date(timeIntervalSince1970: 1e9 + (hours + ahead) * 3600), steady: hours * 3600, boot: "a")) / 3600 }
        XCTAssertEqual(lead(1, ahead: -48), 0); XCTAssertEqual(lead(20, ahead: -48), 0); XCTAssertEqual(lead(21, ahead: 0), 0, "Corrected, not ahead")
        XCTAssertEqual(lead(22, ahead: -48), 0); XCTAssertEqual(lead(40, ahead: 48), 48); XCTAssertEqual(lead(50, ahead: 48), 48, "Each direction has its own day"); XCTAssertEqual(lead(65, ahead: 48), 0)
        XCTAssertEqual(lead(66, ahead: -48), 0); XCTAssertEqual(lead(91, ahead: -48), 0); XCTAssertEqual(lead(92, ahead: 0), 48, "It stayed for a day, so it was believed")
    }
    /// Busy or quiet for `minutes` by the clock nobody can set, with the Mac's own clock `ahead`.
    private func watch(_ engine: AlertEngine, _ start: Date, from: Double, minutes: Double, busy: Bool, ahead: Double = 0, lead: Double = 0) async -> [AlertEvent] {
        var events: [AlertEvent] = []
        for step in 0...Int(minutes * 6) {
            let passed = from * 60 + Double(step) * 10; var value = snapshot(start.addingTimeInterval(passed + ahead), [process(1, cpu: busy ? 400 : 0)], cadence: 10); value.steadyTime = 1000 + passed
            events += await engine.evaluate(value, lead: lead)
        }
        return events
    }
    func testAWrongDateEndsNoAlert() async {
        let engine = AlertEngine(settings: .init(enabledRules: [.appCPU], lifetime: 86_400)), start = Date(), week = 8 * 86_400.0
        var seen = await watch(engine, start, from: 0, minutes: 6, busy: true); seen += await watch(engine, start, from: 6.5, minutes: 6, busy: true, ahead: week, lead: week)
        XCTAssertEqual(Set(seen.map(\.id)).count, 1); XCTAssertEqual(seen.filter(\.notificationEligible).count, 1); let kept = await engine.events(); XCTAssertEqual(kept.first?.observationSuspended, false, "Watched again")
        // Amid opened again while the date is still wrong; history says by how much.
        let second = AlertEngine(settings: .init(enabledRules: [.appCPU], lifetime: 86_400)); await second.restore(events: kept, now: start.addingTimeInterval(13 * 60))
        let after = await watch(second, start, from: 13, minutes: 6, busy: true, ahead: week, lead: week); XCTAssertEqual(Set(after.map(\.id)), Set(seen.map(\.id))); XCTAssertFalse(after.contains(where: \.notificationEligible))
    }
    func testTheHourBetweenNoticesIsARealOne() async {
        // Set ahead, set back, and set back while nothing was watched.
        for (ahead, pause) in [(8 * 86_400.0, false), (-2 * 86_400, false), (-2 * 86_400, true)] {
            let engine = AlertEngine(settings: .init(enabledRules: [.appCPU], lifetime: 7 * 86_400)), start = Date(), lead = max(0, ahead)
            var sent = await watch(engine, start, from: 0, minutes: 6, busy: true).filter(\.notificationEligible).count; XCTAssertEqual(sent, 1)
            _ = await watch(engine, start, from: 6.5, minutes: 6, busy: false); if pause { await engine.suspendObservation() }
            sent = await watch(engine, start, from: 20, minutes: 6, busy: true, ahead: ahead, lead: lead).filter(\.notificationEligible).count; XCTAssertEqual(sent, 0, "26 minutes later \(ahead)")
            _ = await watch(engine, start, from: 27, minutes: 6, busy: false, ahead: ahead, lead: lead)
            sent = await watch(engine, start, from: 70, minutes: 6, busy: true, ahead: ahead, lead: lead).filter(\.notificationEligible).count; XCTAssertEqual(sent, 1, "More than an hour later \(ahead)")
        }
        // Sent under a wrong date that has been corrected: it can't hold later ones back.
        let engine = AlertEngine(settings: .init(enabledRules: [.appCPU])), start = Date(); var old = alert(startedAt: start.addingTimeInterval(-60)); old.recoveredAt = start; old.lastNotificationAt = start.addingTimeInterval(8 * 86_400)
        await engine.restore(events: [old], now: start); let sent = await watch(engine, start, from: 0, minutes: 6, busy: true).filter(\.notificationEligible).count; XCTAssertEqual(sent, 1)
        // Opened again ten minutes after a notice, but paused or locked before the first sample: that time counts too.
        for (minutes, sends) in [(20.0, false), (50, true)] {
            let engine = AlertEngine(settings: .init(enabledRules: [.appCPU])); old.lastNotificationAt = start.addingTimeInterval(-600); await engine.restore(events: [old], now: start, steady: 1000)
            var failed = snapshot(start.addingTimeInterval(7200), []); failed.availability = .denied; _ = await engine.evaluate(failed) // A failed reading under a wrong date says nothing.
            let opened = await watch(engine, start, from: minutes, minutes: 6, busy: true); XCTAssertEqual(Set(opened.map(\.id)).count, 1); XCTAssertEqual(opened.first?.notificationEligible, sends, "\(minutes)")
            XCTAssertEqual(opened.first?.lastNotificationAt == old.lastNotificationAt, !sends, "A held back one says when the last was really sent")
        }
    }
    func testADateThatStaysIsBelievedAndHistoryStillExpires() async {
        for restarted in [true, false] {
            let clock = Clock(), store = await seeded(clock)
            clock.setAhead(8 * 86_400)
            if restarted { clock.restart(); await timed(clock).load() }
            else {
                await store.expireRecent(now: clock.now); var left = await reload().aggregates.count; XCTAssertGreaterThan(left, 0)
                clock.pass(86_400); await store.expireRecent(now: clock.now); left = await reload().aggregates.count; XCTAssertEqual(left, 0)
            }
            let saved = await reload(); XCTAssertTrue(saved.aggregates.isEmpty); XCTAssertTrue(saved.alerts.isEmpty)
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func testHistoryStillExpiresAfterTheMacWasAsleepOrAmidWasClosed() async {
        for closed in [true, false] {
            let clock = Clock(), store = await seeded(clock); clock.pass(8 * 86_400)
            if closed { await timed(clock).load() } else { await store.expireRecent(now: clock.now) }
            let saved = await reload(); XCTAssertTrue(saved.aggregates.isEmpty); XCTAssertTrue(saved.alerts.isEmpty)
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func testAClockSetBackStopsNeitherHistoryNorAlerts() async {
        let store = HistoryStore(directory: directory, keyProvider: keys), engine = AlertEngine(settings: .init(enabledRules: [.appCPU])), start = minute(0)
        await store.updateSettings(.init(retention: .week), now: start.addingTimeInterval(-7200))
        var opened: [AlertEvent] = []
        for step in 0...61 { let value = snapshot(start.addingTimeInterval(Double(step) * 5), [process(1, cpu: 400)]); await store.ingest(value); opened += await engine.evaluate(value) }
        XCTAssertEqual(Set(opened.map(\.id)).count, 1)
        let back = start.addingTimeInterval(-3600); var after: [AlertEvent] = []
        for step in 0...61 { let value = snapshot(back.addingTimeInterval(Double(step) * 5), [process(1, cpu: 400)]); await store.ingest(value); after.append(contentsOf: await engine.evaluate(value)) }
        let kept = await store.state(); XCTAssertEqual(kept.recentSnapshots.count, 62); XCTAssertNil(kept.error)
        XCTAssertGreaterThanOrEqual(kept.aggregates.filter { $0.entityID == "system" && $0.start < start }.count, 5)
        XCTAssertEqual(after.first?.observationSuspended, true); XCTAssertEqual(after.last?.observationSuspended, false, "The same alert, watched again")
        XCTAssertFalse(after.contains(where: \.notificationEligible))
    }
    func testAnAverageCountsTimeNotSamples() async throws {
        let store = HistoryStore(directory: directory, keyProvider: keys), hour = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 2 * 86400)
        await store.updateSettings(.init(retention: .week), now: hour)
        await store.ingest(snapshot(hour, [process(1, cpu: 100)], cadence: 2, system: 100))
        for step in 1...150 { await store.ingest(snapshot(hour.addingTimeInterval(Double(step) * 2), [process(1, cpu: 100)], cadence: 2, system: 100)) }
        for step in 1...30 { await store.ingest(snapshot(hour.addingTimeInterval(300 + Double(step) * 10), [process(1, cpu: 0)], cadence: 10, system: 0)) }
        let minutes = await store.state().aggregates
        await store.expireRecent(now: Date())
        let hours = await store.state().aggregates.filter { $0.resolution == 3600 }
        for rows in [minutes, hours] {
            for entity in ["system", "app:bundle:/Applications/Editor.app"] {
                let mine = rows.filter { $0.entityID == entity }; XCTAssertFalse(mine.isEmpty)
                XCTAssertEqual(try XCTUnwrap(mine.average(\.cpu, over: \.cpuObservedSeconds)), 50, accuracy: 1)
                XCTAssertEqual(mine.compactMap(\.cpu.maximum).max(), 100); XCTAssertEqual(mine.compactMap(\.cpu.minimum).min(), 0)
            }
        }
        XCTAssertNil([HistoryAggregate]().average(\.cpu, over: \.cpuObservedSeconds))
    }

    // MARK: Alerts
    func testAnAlertSaysItIsNoLongerObservedOnceAndNothingElse() async {
        for ending in ["gone", "unavailable", "gap"] {
            let engine = AlertEngine(settings: .init(enabledRules: [.appCPU])), start = Date(); var id: UUID?
            for step in 0...61 { if let event = await engine.evaluate(snapshot(start.addingTimeInterval(Double(step) * 5), [process(1, cpu: 400)])).first { id = event.id } }
            var last = snapshot(start.addingTimeInterval(ending == "gap" ? 900 : 310), ending == "gone" ? [] : [process(1, cpu: 400)])
            if ending == "unavailable" { last.availability = .denied }
            let told = await engine.evaluate(last)
            XCTAssertEqual(told.map(\.id), [id], ending); XCTAssertEqual(told.first?.observationSuspended, true, ending); XCTAssertEqual(told.first?.notificationEligible, false, ending)
            last.timestamp += 5; let again = await engine.evaluate(last); XCTAssertTrue(again.isEmpty, ending)
            let paused = await engine.suspendObservation(); XCTAssertTrue(paused.isEmpty, "Already said")
        }
    }
    func testAnAlertChangedWhilePausedIsSaved() async {
        let store = HistoryStore(directory: directory, keyProvider: keys); await store.updateSettings(.init(retention: .week))
        var event = alert(); await store.recordAlerts([event]); await store.updateSettings(.init(retention: .week, paused: true))
        event.dismissedAt = Date(); await store.amendAlerts([event, alert("Unknown")])
        let saved = await reload(); XCTAssertEqual(saved.alerts.count, 1, "Changing never adds"); XCTAssertNotNil(saved.alerts.first?.dismissedAt)
    }
    func testAReadingAlreadyUnderWayDoesNotUndoADismissal() async {
        let store = HistoryStore(directory: directory, keyProvider: keys); await store.updateSettings(.init(retention: .week))
        var event = alert(); await store.recordAlerts([event])
        var dismissed = event; dismissed.dismissedAt = Date(); dismissed.notificationEligible = false; await store.amendAlerts([dismissed])
        event.updatedAt += 5
        let kept = await store.recordAlerts([event]); XCTAssertEqual(kept.map(\.notificationEligible), [false], "Nor is it sent")
        await store.amendAlerts([event]); await store.flush()
        let saved = await reload(); XCTAssertNotNil(saved.alerts.first?.dismissedAt)
    }
    func testAnInterruptionThatArrivesLateDoesNotUndoARecovery() async {
        let store = HistoryStore(directory: directory, keyProvider: keys); await store.updateSettings(.init(retention: .week))
        let event = alert(), other = alert("Unwatched"); await store.recordAlerts([event, other])
        var recovered = event, interrupted = [event, other]; recovered.updatedAt += 5; recovered.recoveredAt = recovered.updatedAt
        for i in 0..<2 { interrupted[i].observationSuspended = true; interrupted[i].notificationEligible = false }
        await store.recordAlerts([recovered]); await store.amendAlerts(interrupted); await store.flush()
        let saved = await reload().alerts; XCTAssertEqual(saved.count, 2)
        XCTAssertNotNil(saved.first { $0.id == event.id }?.recoveredAt); XCTAssertEqual(saved.first { $0.id == other.id }?.observationSuspended, true)
        recovered.dismissedAt = Date(); await store.amendAlerts([recovered])
        let dismissed = await reload().alerts.first { $0.id == event.id }; XCTAssertNotNil(dismissed?.dismissedAt)
    }
    func testAnInterruptedMemoryAlertThatRecoversIsObservedAgain() async {
        let engine = AlertEngine(settings: .init(enabledRules: [.memoryPressure])), start = Date(); var last: AlertEvent?
        func evaluate(_ seconds: Double, _ pressure: Pressure) async {
            var value = snapshot(start.addingTimeInterval(seconds), []); value.system.memory.pressure = pressure
            if let event = await engine.evaluate(value).last { last = event }
        }
        for step in 0...13 { await evaluate(Double(step) * 5, .warning) }
        XCTAssertNotNil(last); XCTAssertNil(last?.recoveredAt); await engine.suspendObservation()
        for step in 14...80 { await evaluate(Double(step) * 5, .normal) }
        XCTAssertNotNil(last?.recoveredAt); XCTAssertEqual(last?.observationSuspended, false)
    }
    func testAClockSetBackWhileNothingIsInMemoryDoesNotHoldAlertsBack() async {
        let store = HistoryStore(directory: directory, keyProvider: keys), start = minute(0), back = start.addingTimeInterval(-3600)
        await store.updateSettings(.init(retention: .off), now: start.addingTimeInterval(-60)); await store.updateSettings(.init(retention: .week), now: start)
        await store.ingest(snapshot(back, [process(1)]))
        let early = await store.recordAlerts([alert(startedAt: back.addingTimeInterval(-300), updatedAt: back)]); XCTAssertTrue(early.isEmpty, "Still from before saving was on")
        await store.ingest(snapshot(back.addingTimeInterval(5), [process(1)]))
        let kept = await store.recordAlerts([alert(startedAt: back.addingTimeInterval(5))]); XCTAssertEqual(kept.count, 1)
    }
    func testAnInterruptedAlertThatWasNeverRecordedStaysOut() async {
        let store = HistoryStore(directory: directory, keyProvider: keys); await store.updateSettings(.init(retention: .week))
        var event = alert(); event.observationSuspended = true
        let kept = await store.recordAlerts([event]); XCTAssertTrue(kept.isEmpty)
    }

    func testChangingOneRuleDoesNotStartTheOthersAgain() async {
        var settings = AlertSettings(); let engine = AlertEngine(settings: settings), start = Date(); var opened: [Date] = []
        var server = process(1, "node", project: "/w/a", runtime: "Node.js", cpu: 0); server.endpoints = [Endpoint(address: "127.0.0.1", port: 3000, family: "IPv4", scope: "Loopback")]
        for step in 0...720 {
            if step == 700 { settings.diskThresholdBytes *= 2; settings.enabledRules.remove(.swapGrowth); await engine.updateSettings(settings) }
            let time = start.addingTimeInterval(Double(step) * 10)
            opened += await engine.evaluate(snapshot(time, [server], cadence: 10)).filter { $0.category == .lowActivityServer }.map(\.updatedAt)
        }
        XCTAssertEqual(opened.first, start.addingTimeInterval(7200))
        // Excluding a project does start it again: what counted so far may have been part of it.
        settings.excludedProjects = ["/w/b"]; let interrupted = await engine.updateSettings(settings); XCTAssertEqual(interrupted.map(\.category), [.lowActivityServer])
    }
    func testARuleThatIsOffDoesNotSayItsAlertIsOver() async {
        for (category, other) in [(AlertCategory.memoryPressure, AlertCategory.swapGrowth), (.swapGrowth, .memoryPressure)] {
            let engine = AlertEngine(settings: .init(enabledRules: [category])), start = Date(); var event = alert(category: category, startedAt: start); event.entityID = "system"
            await engine.watchForTesting([event]); await engine.updateSettings(.init(enabledRules: [other]))
            for step in 0...70 { var value = snapshot(start.addingTimeInterval(Double(step) * 5), []); value.system.memory.pressure = .normal; value.system.memory.swapUsed = 0; _ = await engine.evaluate(value) }
            let left = await engine.events(); XCTAssertEqual(left.count, 1); XCTAssertNil(left.first?.recoveredAt, category.rawValue); XCTAssertEqual(left.first?.observationSuspended, true, category.rawValue)
        }
    }
    func testAnAlertThatHistoryDroppedDoesNotComeBackAsTheSameOne() async {
        let engine = AlertEngine(settings: .init(enabledRules: [.appCPU], lifetime: 900)), start = Date(); var ids: [UUID] = []
        // Busy for six minutes, gone for twenty, busy again.
        for step in 0...384 {
            let seconds = Double(step) * 5, busy = seconds <= 360 || seconds >= 1560
            ids += await engine.evaluate(snapshot(start.addingTimeInterval(seconds), busy ? [process(1, cpu: 400)] : [])).filter { !$0.observationSuspended }.map(\.id)
        }
        XCTAssertEqual(Set(ids).count, 2)
    }

    // MARK: Agents, folders and Stop
    func testAProcessThatMovesIntoAnExcludedProjectIsNoticedAtOnce() async throws {
        for name in ["a", "b"] { try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true) }
        // Not sh, which becomes bash: a process that runs another program is read again anyway.
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/bash"); child.currentDirectoryURL = directory.appendingPathComponent("a")
        child.arguments = ["-c", "until [ -e ../go ]; do sleep 0.02; done; cd ../b; : > ../moved; while :; do sleep 0.05; done"]
        try child.run(); defer { child.terminate() } // Waiting for the exit can block an async test forever.
        // Nothing is due for a refresh by itself.
        let sampler = Sampler(mode: .incremental(metadataRefresh: 1e6, youngProcessAge: 0, idleRefresh: 1e6)), pid = child.processIdentifier
        func folder(following: Bool) async -> String? { await sampler.sample(followingFolders: following).processes.first { $0.identity.pid == pid }?.workingDirectory.map { ($0 as NSString).lastPathComponent } }
        var now = await folder(following: true); XCTAssertEqual(now, "a")
        FileManager.default.createFile(atPath: directory.appendingPathComponent("go").path, contents: nil)
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: directory.appendingPathComponent("moved").path) { try await Task.sleep(for: .milliseconds(10)) }
        now = await folder(following: false); XCTAssertEqual(now, "a", "Folders are otherwise read again later")
        now = await folder(following: true); XCTAssertEqual(now, "b")
    }
    func testAnAgentThatCannotBeReadHasNotEnded() {
        var tracker = AgentTracker(); let start = Date(), agent = process(10, "claude", project: "/w/a", runtime: "Claude Code CLI"), server = process(11, "node", parent: 10, project: "/w/a")
        XCTAssertEqual(tracker.observe(snapshot(start, [agent, server])).sessions.count, 1)
        var unread = snapshot(start.addingTimeInterval(5), [server]); unread.unread = [agent.identity]
        for step in 1...200 { unread.timestamp = start.addingTimeInterval(Double(step) * 5); XCTAssertTrue(tracker.observe(unread).leftovers.isEmpty) }
        XCTAssertEqual(tracker.observe(snapshot(start.addingTimeInterval(1005), [agent, server])).sessions.first?.processes.count, 2)
        // Once it is neither read nor running, the ten minutes begin.
        XCTAssertTrue(tracker.observe(snapshot(start.addingTimeInterval(1010), [server])).leftovers.isEmpty)
        XCTAssertEqual(tracker.observe(snapshot(start.addingTimeInterval(1611), [server])).leftovers.count, 1)
    }
    func testAClockSetBackDoesNotDelayWhatWasLeftRunning() {
        var tracker = AgentTracker(); let start = Date(), agent = process(10, "claude", runtime: "Claude Code CLI"), server = process(11, "node", parent: 10)
        _ = tracker.observe(snapshot(start, [agent, server])); _ = tracker.observe(snapshot(start.addingTimeInterval(5), [server]))
        let back = start.addingTimeInterval(-3600)
        XCTAssertTrue(tracker.observe(snapshot(back, [server])).leftovers.isEmpty)
        XCTAssertEqual(tracker.observe(snapshot(back.addingTimeInterval(601), [server])).leftovers.count, 1)
    }
    func testANewProjectFolderCountsAtTheNextSampleAndKeepsCPU() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["600"]; child.currentDirectoryURL = directory
        try child.run(); defer { child.terminate() }
        let sampler = Sampler(mode: .incremental()), pid = child.processIdentifier
        func own(_ roots: [String]) async throws -> ProcessSample { let sample = await sampler.sample(projectBoundaries: roots); return try XCTUnwrap(sample.processes.first { $0.identity.pid == pid }) }
        _ = try await own([]); try await Task.sleep(for: .milliseconds(50)); let before = try await own([])
        let folder = try XCTUnwrap(before.workingDirectory); XCTAssertNil(before.projectPath)
        let cached = try await own([folder]); XCTAssertNil(cached.projectPath, "Folders are otherwise read again later")
        await sampler.rereadDetails(); let after = try await own([folder])
        XCTAssertEqual(after.projectPath.map { ($0 as NSString).lastPathComponent }, directory.lastPathComponent); XCTAssertNotNil(after.cpuPercent)
    }
}

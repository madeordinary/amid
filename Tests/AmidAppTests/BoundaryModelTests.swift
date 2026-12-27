import XCTest
import CryptoKit
@testable import AmidCore
@testable import AmidApp

/// The app's half of `BoundaryTests`: what the window, the alert engine and quitting do when settings and history disagree.
@MainActor
final class BoundaryModelTests: XCTestCase {
    private final class Keys: HistoryKeyProvider, @unchecked Sendable {
        private let inner = EphemeralHistoryKeyProvider(), lock = NSLock(); private var locked = false, readsLeft: Int?
        func setLocked(_ value: Bool) { lock.withLock { locked = value; readsLeft = nil } }
        func lock(afterReads count: Int) { lock.withLock { readsLeft = count } }
        func key() throws -> SymmetricKey { try existingKey() }
        func existingKey() throws -> SymmetricKey { if lock.withLock({ if let left = readsLeft { if left == 0 { locked = true } else { readsLeft = left - 1 } }; return locked }) { throw HistoryStorageError.keychain(errSecInteractionNotAllowed) }; return try inner.key() }
    }
    private let keys = Keys()
    private var directory = URL(fileURLWithPath: "/")
    override func setUp() async throws { directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-model-" + UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func alert(_ category: AlertCategory = .appCPU, startedAt: Date = Date()) -> AlertEvent {
        AlertEvent(id: UUID(), category: category, entityID: category == .appCPU ? "bundle:/Applications/Editor.app" : "system", title: "Fixture", detail: "Synthetic", startedAt: startedAt, updatedAt: Date(), lastNotificationAt: startedAt, notificationEligible: true)
    }
    private func seed(_ settings: HistorySettings, alerts: [AlertEvent] = []) async { let store = HistoryStore(directory: directory, keyProvider: keys); await store.updateSettings(settings); await store.recordAlerts(alerts); await store.flush() }
    private func open(notifier: FakeNotifier? = nil) async -> (AppModel, HistoryStore) {
        let store = HistoryStore(directory: directory, keyProvider: keys), model = AppModel(store: store, arguments: ["Amid"], notifier: notifier)
        await model.retryStore()
        return (model, store)
    }
    private func until(_ what: String, _ condition: () async -> Bool) async { for _ in 0..<200 { if await condition() { return }; try? await Task.sleep(for: .milliseconds(10)) }; XCTFail("Never: " + what) }

    /// A reading can be over in milliseconds, so this looks between any two steps of the main actor.
    private func untilReading(_ model: AppModel) async { let end = Date().addingTimeInterval(20); while !model.busy, Date() < end { await Task.yield() }; XCTAssertTrue(model.busy, "No reading began") }

    func testSavedSettingsThatCannotBeReadAreNeitherAskedAgainNorReplaced() async {
        let saved = HistorySettings(retention: .month, aliases: ["a": "Mine"], excludedApplications: ["owned.x"])
        await seed(saved); keys.setLocked(true)
        let (model, _) = await open()
        XCTAssertTrue(model.settingsUnknown); XCTAssertFalse(model.showOnboarding, "The first-run question would cover the way back")
        await model.acceptHistory(.day); model.change { $0.retention = .day }; model.setAlias("b", value: "New"); model.togglePause(); model.setKeepAwakeBatteryFloor(50); await model.notifications(true); model.startKeepAwake(.oneHour)
        let asked = await model.changeOrAsk { $0.retention = .off }; XCTAssertNil(asked)
        XCTAssertNil(model.keepAwake.session, "The saved battery level isn't known"); model.keepAwake.stop()
        XCTAssertEqual(model.settings, HistorySettings()); XCTAssertEqual(model.statusTitle, "Saved history is unavailable")
        keys.setLocked(false); await model.retryStore()
        XCTAssertEqual(model.settings, saved); XCTAssertFalse(model.settingsUnknown); XCTAssertFalse(model.showOnboarding)
    }
    func testANewStoreStillAsksTheFirstQuestion() async {
        let (model, _) = await open()
        XCTAssertTrue(model.showOnboarding); XCTAssertFalse(model.settingsLocked)
    }
    func testClearAsksWhatToDoWhenTheKeychainIsLocked() async {
        let saved = HistorySettings(retention: .month, excludedApplications: ["owned.x"])
        await seed(saved, alerts: [alert()])
        let (model, _) = await open(); XCTAssertEqual(model.alertEvents.count, 1)
        keys.setLocked(true); await model.clearHistory()
        XCTAssertTrue(model.clearRefused); XCTAssertEqual(model.alertEvents.count, 1, "Nothing on screen changes either"); XCTAssertEqual(model.settings, saved)
        model.clearRefused = false; keys.setLocked(false); await model.clearHistory()
        XCTAssertFalse(model.clearRefused); XCTAssertTrue(model.alertEvents.isEmpty); XCTAssertEqual(model.settings, saved)
        keys.setLocked(true); await model.clearHistory(resettingPreferences: true)
        XCTAssertEqual(model.settings, HistorySettings()); XCTAssertTrue(model.showOnboarding)
    }
    func testADismissedAlertStaysDismissedAfterARestartAndIsNotOpenedAgain() async {
        let event = alert()
        await seed(.init(retention: .week), alerts: [event])
        let (model, store) = await open(); model.change { $0.paused = true }; await until("paused") { await store.metadata().settings.paused }
        model.dismissAlert(event); XCTAssertTrue(model.alertEvents.isEmpty)
        await until("saved") { await store.metadata().alerts.first?.dismissedAt != nil }
        let (next, _) = await open()
        XCTAssertTrue(next.alertEvents.isEmpty)
        let known = await next.alerts.events(); XCTAssertEqual(known.map(\.id), [event.id], "The engine still knows it, so the same condition is not news"); XCTAssertNotNil(known.first?.dismissedAt)
    }
    func testAfterALaunchAndAPauseAnOpenAlertIsNoLongerCalledActive() async {
        await seed(.init(retention: .week), alerts: [alert()])
        let (model, store) = await open()
        XCTAssertEqual(model.alertEvents.first?.observationSuspended, true, "Nothing is watching it yet"); XCTAssertEqual(model.openAlertCount, 0)
        let watched = alert(.memoryPressure); await store.recordAlerts([watched]); await model.alerts.watchForTesting([watched])
        await model.refreshHistoryPresentation(); XCTAssertEqual(model.openAlertCount, 1)
        model.togglePause()
        await until("interrupted") { model.openAlertCount == 0 }
        XCTAssertEqual(model.alertEvents.count, 2, "Both stay listed")
    }
    func testAChangedAlertSettingLeavesNoAlertCalledActive() async {
        await seed(.init(retention: .week)); let (model, store) = await open()
        let watched = alert(.memoryPressure); await store.recordAlerts([watched]); await model.alerts.watchForTesting([watched])
        await model.refreshHistoryPresentation(); XCTAssertEqual(model.openAlertCount, 1)
        model.change { $0.alertEnabledRules.removeAll { $0 == AlertCategory.memoryPressure.rawValue } }
        await until("interrupted") { model.openAlertCount == 0 }; XCTAssertEqual(model.alertEvents.count, 1, "It stays listed")
    }
    func testNothingOfAnAppIsSavedOnTheWayToExcludingIt() async {
        await seed(.init(retention: .week)); let (model, store) = await open()
        let watched = alert(.memoryPressure); await store.recordAlerts([watched]); await model.alerts.watchForTesting([watched])
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 - 60)
        func ingest(_ seconds: Double, _ app: String) async {
            let process = ProcessSample(identity: .init(bootID: "b", pid: 7, uid: 501, startSeconds: 7, startMicroseconds: 0), parentPID: 1, executable: "/x/\(app)", name: app, cpuPercent: 90, memoryBytes: 1 << 30,
                                        memoryMethod: .footprint, applicationID: "bundle:/Applications/\(app).app", applicationName: app, groupingReason: "fixture", portAvailability: .available)
            await store.ingest(Snapshot(timestamp: start.addingTimeInterval(seconds), processes: [process], cadence: 5, expectedCadence: 5, availability: .available))
        }
        // The first sample is saved. The second is in memory only when the app is excluded, and the save that follows fails.
        await ingest(1, "Editor"); await ingest(6, "Secret")
        keys.lock(afterReads: 1); model.settings.excludedApplications = ["bundle:/Applications/Secret.app"]; await model.saveSettings()
        keys.setLocked(false); let disk = HistoryStore(directory: directory, keyProvider: keys); await disk.load()
        let names = await disk.state().aggregates.map(\.entityID); XCTAssertFalse(names.isEmpty); XCTAssertFalse(names.contains { $0.contains("Secret") }, "\(names)")
    }
    func testWithHistoryOffAStaleSampleLeavesTheScreenBeforeItsIconsGo() async {
        final class Seen: @unchecked Sendable { var empty: Bool? }
        await seed(.init(retention: .off)); let (model, _) = await open(), seen = Seen()
        model.snapshot = Snapshot(timestamp: Date().addingTimeInterval(-1000), cadence: 5, expectedCadence: 5, availability: .available)
        model.showAgentsForTesting(AgentActivity(), applications: [ResourceGroup(id: "a", name: "A", processes: [])]); model.selectedGroupID = "a"
        withObservationTracking { _ = model.selectedGroupID } onChange: { MainActor.assumeIsolated { seen.empty = model.applications.isEmpty } }
        await model.expireMemoryHistory(); XCTAssertEqual(seen.empty, true, "Or a redraw in between would collect the icons again")
    }
    func testAClearRefusedAtTheLastMomentKeepsWhatTheAlertsKnow() async {
        let event = alert(); await seed(.init(retention: .week), alerts: [event])
        let (model, _) = await open(); keys.lock(afterReads: 1); await model.clearHistory()
        XCTAssertTrue(model.clearRefused); XCTAssertEqual(model.alertEvents.count, 1)
        let known = await model.alerts.events(); XCTAssertEqual(known.map(\.id), [event.id], "Or the same condition would notify again")
    }
    func testLoadingSavedProjectFoldersMeasuresNothingYet() async {
        var saved = HistorySettings(retention: .week); saved.projectBoundaries = ["/work/shop"]; await seed(saved)
        let (model, _) = await open(); XCTAssertEqual(model.settings.projectBoundaries, ["/work/shop"])
        try? await Task.sleep(for: .milliseconds(500)); XCTAssertTrue(model.snapshot.processes.isEmpty, "The alert rules and exclusions come first")
    }
    func testClearForgetsTheIconsToo() async throws {
        let (model, _) = await open(), finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.bundleURL?.path)
        for clear in [true, false] {
            _ = AppIcons.shared.image(for: ApplicationIdentity.canonical("bundle:" + finder)); XCTAssertFalse(AppIcons.shared.isEmpty)
            if clear { await model.clearHistory() } else { model.forgetWithoutHistory() }
            XCTAssertTrue(AppIcons.shared.isEmpty)
        }
    }
    func testTurningHistoryOnForgetsWhatTheEngineSawWhileItWasOff() async {
        let (model, _) = await open(); model.settings.retention = .off; await model.saveSettings()
        _ = await model.alerts.restore(events: [alert()])
        model.settings.retention = .week; await model.saveSettings()
        let known = await model.alerts.events(); XCTAssertTrue(known.isEmpty)
    }
    func testWithHistoryOffNoNotificationOutlivesItsAlertOrTheApp() async {
        for quits in [true, false] {
            let notifier = FakeNotifier(); await seed(.init(retention: .off))
            let (model, store) = await open(notifier: notifier)
            let old = alert(); var recent = alert(.memoryPressure); recent.updatedAt = Date().addingTimeInterval(600)
            await store.recordAlerts([old, recent]); await model.deliver(old); await model.deliver(recent); XCTAssertEqual(notifier.shown.count, 2)
            if quits { await model.prepareToQuit(); XCTAssertTrue(notifier.shown.isEmpty) }
            else { await model.expireMemoryHistory(now: Date().addingTimeInterval(901)); XCTAssertFalse(notifier.shown.contains(old.id.uuidString)) }
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func testQuitAsksOnlyWhileTheLatestSettingsCannotBeSaved() async {
        await seed(.init(retention: .week))
        let (model, store) = await open()
        var unsaved = await model.settingsUnsaved(); XCTAssertFalse(unsaved)
        keys.setLocked(true); model.change { $0.excludedApplications = ["owned.x"] }
        unsaved = await model.settingsUnsaved(); XCTAssertTrue(unsaved)
        keys.setLocked(false); unsaved = await model.settingsUnsaved(); XCTAssertFalse(unsaved, "Trying again worked")
        let reloaded = HistoryStore(directory: directory, keyProvider: keys); await reloaded.load()
        let saved = await reloaded.metadata().settings; XCTAssertEqual(saved.excludedApplications, ["owned.x"])
        // The save failed, and the window has not heard of it yet.
        keys.setLocked(true); model.settings.excludedApplications = ["owned.x", "owned.y"]; await store.updateSettings(model.settings)
        XCTAssertNil(model.storeError); unsaved = await model.settingsUnsaved(); XCTAssertTrue(unsaved)
        // An earlier save is still running when the time is up, so the store has not heard of the last change.
        keys.setLocked(false); unsaved = await model.settingsUnsaved(); XCTAssertFalse(unsaved)
        model.settings.excludedApplications = ["owned.z"]; unsaved = await model.settingsUnsaved(attempts: 0); XCTAssertTrue(unsaved)
    }
    func testQuitDoesNotAskAboutAChangeMadeWhileItLooks() async {
        await seed(.init(retention: .week)); let (model, _) = await open()
        for n in 0..<60 {
            let asks = Task { await model.settingsUnsaved() }
            for _ in 0..<(n % 12) { await Task.yield() }
            model.setAlias("a", value: "Name \(n)")
            let unsaved = await asks.value; XCTAssertFalse(unsaved, "\(n)")
        }
    }
    func testResumingForgetsWhenTheLastReadingWasAtOnce() async {
        await seed(.init(retention: .week)); let (model, _) = await open()
        await model.refresh(); XCTAssertFalse(model.awaitingFirstSample)
        model.togglePause(); model.togglePause(); XCTAssertTrue(model.awaitingFirstSample, "Forgotten later, it could be the new reading's time")
        model.togglePause()
    }
    func testAReadingThatNeverComesIsNotShownAsCurrent() async {
        var chosen = HistorySettings(retention: .week); chosen.numericMenuMetric = "memory"; await seed(chosen); let (model, _) = await open(); model.fullWindowVisible = true
        await model.refresh(); XCTAssertTrue(model.readingsAreLive); XCTAssertNotEqual(model.menuTitle, "—"); XCTAssertTrue(model.overviewPresentation.live)
        model.checkReadingAge(now: Date().addingTimeInterval(29)); XCTAssertTrue(model.readingsAreLive)
        model.checkReadingAge(now: Date().addingTimeInterval(-3600)); XCTAssertFalse(model.readingsAreLive, "The clock was set back: nobody knows how old it is")
        model.checkReadingAge(now: Date().addingTimeInterval(40)); XCTAssertFalse(model.readingsAreLive); XCTAssertFalse(model.overviewPresentation.live)
        XCTAssertEqual(model.menuTitle, "—"); XCTAssertEqual(model.statusTitle, "Sample stale"); XCTAssertEqual(model.overviewStatusTitle, "Sample stale")
        await model.refresh(); XCTAssertTrue(model.readingsAreLive); XCTAssertNotEqual(model.menuTitle, "—")
        model.checkReadingAge(now: Date().addingTimeInterval(40)); model.togglePause(); XCTAssertFalse(model.readingsAreLate, "Nothing is expected while paused")
        model.togglePause(); XCTAssertEqual(model.menuTitle, "—", "The numbers from before the pause"); XCTAssertEqual(model.menuAccessibilityValue, "Resuming"); model.togglePause()
    }
    func testPressureFromAnOldReadingIsNotShownAsHappeningNow() async {
        await seed(.init(retention: .week)); let (model, _) = await open(); await model.refresh()
        var tight = model.snapshot; tight.system.memory.pressure = .critical; model.snapshot = tight; XCTAssertEqual(model.menuSymbol, "exclamationmark.triangle")
        model.checkReadingAge(now: Date().addingTimeInterval(40)); XCTAssertNotEqual(model.menuSymbol, "exclamationmark.triangle"); XCTAssertEqual(model.menuAccessibilityValue, "Sample stale")
    }
    func testStartingOverEndsKeepAwake() async {
        final class Holder: PowerAssertionHolding { var releases = 0; func hold(for seconds: TimeInterval, display: Bool) -> PowerHoldResult { .held }; func release() { releases += 1 } }
        let holder = Holder(), model = AppModel(arguments: ["Amid"], keepAwake: KeepAwakeController(holder: holder, reading: { PowerReading(onBattery: false, batteryPercent: nil, heat: .nominal, hasBattery: false) }))
        model.settings = .init(retention: .week, paused: true); model.setKeepAwakeDisplay(true); model.startKeepAwake(.indefinitely)
        await model.clearHistory(); XCTAssertNotNil(model.keepAwake.session, "Clear History alone is about history")
        let over = Task { await model.clearHistory(resettingPreferences: true) }; while !model.clearingHistory { await Task.yield() }; model.startKeepAwake(.oneHour); model.startKeepAwake(untilTimeOf: Date()); await over.value; XCTAssertNil(model.keepAwake.session, "Its controls are hidden until the first question is answered"); XCTAssertEqual(holder.releases, 1)
    }
    func testAReadingUnderWayDoesNotBringBackWhatWasJustForgotten() async {
        await seed(.init(retention: .off)); let (model, _) = await open(); await model.refresh()
        let reading = Task { await model.refresh() }; await untilReading(model)
        let observation = model.observationID; await model.expireMemoryHistory(now: Date().addingTimeInterval(901)); await reading.value
        XCTAssertEqual(model.observationID, observation, "Only that reading is dropped, not a review or a save under way")
        XCTAssertEqual(model.snapshot.availability, .stale); XCTAssertTrue(model.snapshot.processes.isEmpty)
    }
    func testAReadingFromBeforeHistoryWasTurnedOnIsNotSaved() async {
        await seed(.init(retention: .off)); let (model, store) = await open(); await model.refresh()
        let reading = Task { await model.refresh() }; await untilReading(model)
        model.settings.retention = .week; await model.saveSettings(); await reading.value; await store.flush()
        var rows = await store.state().aggregates; XCTAssertTrue(rows.isEmpty); let judged = await model.alerts.hasSampled; XCTAssertFalse(judged, "An alert that began then would never be saved")
        // Off and on again, all within one reading.
        await model.refresh(); let again = Task { await model.refresh() }; await untilReading(model)
        model.settings.retention = .off; await model.saveSettings(); model.settings.retention = .week; await model.saveSettings(); await again.value; await store.flush()
        rows = await store.state().aggregates; XCTAssertTrue(rows.isEmpty)
    }
    func testWakingUpBehindTheLockScreenMeasuresNothing() async {
        await seed(.init(retention: .week)); let (model, _) = await open()
        await model.setSuspension("sleep", enabled: true); await model.macDidWake(session: ["CGSSessionScreenIsLocked": true])
        XCTAssertFalse(model.sleeping); XCTAssertTrue(model.locked); XCTAssertTrue(model.snapshot.processes.isEmpty)
        await model.setSuspension("screen", enabled: false); XCTAssertFalse(model.locked); XCTAssertFalse(model.snapshot.processes.isEmpty)
        await model.setSuspension("sleep", enabled: true); await model.macDidWake(session: [:]); XCTAssertFalse(model.locked); XCTAssertFalse(model.snapshot.processes.isEmpty)
    }
    func testSwitchesFollowWhatSystemSettingsSay() async {
        var chosen = HistorySettings(retention: .week); chosen.launchAtLogin = true; chosen.notificationsEnabled = true; await seed(chosen); let notifier = FakeNotifier(), (model, store) = await open(notifier: notifier)
        await model.matchSystemSettings(opensAtLogin: true); XCTAssertTrue(model.settings.launchAtLogin); XCTAssertTrue(model.settings.notificationsEnabled)
        notifier.allows = false; await model.matchSystemSettings(opensAtLogin: false)
        XCTAssertFalse(model.settings.launchAtLogin); XCTAssertFalse(model.settings.notificationsEnabled); let saved = await store.metadata().settings; XCTAssertEqual(saved, model.settings)
        notifier.allows = true; await model.matchSystemSettings(opensAtLogin: true); XCTAssertTrue(model.settings.launchAtLogin); XCTAssertFalse(model.settings.notificationsEnabled, "Allowed is not the same as wanted")
    }
    func testClearDuringAResumeLeavesNothingResuming() async {
        await seed(.init(retention: .week, paused: true)); let (model, _) = await open()
        model.togglePause(); XCTAssertEqual(model.statusTitle, "Resuming")
        let clear = Task { await model.clearHistory() }
        while !model.clearingHistory { await Task.yield() }
        XCTAssertNotEqual(model.statusTitle, "Resuming"); XCTAssertFalse(model.awaitingFirstSample, "Nothing is measured until the Clear is done")
        await clear.value; model.togglePause()
    }
    func testASecondCopyDoesNothingWithTheHistory() async {
        await seed(.init(retention: .week))
        let store = HistoryStore(directory: directory, keyProvider: keys), model = AppModel(store: store, arguments: ["Amid"])
        model.standDown(); await model.start(); await model.refresh(); await model.retryStore()
        let state = await store.metadata(); XCTAssertNil(state.settings.retention, "Not even read"); XCTAssertTrue(model.snapshot.processes.isEmpty)
    }
    func testViewHistoryOpensARangeThatShowsWhenTheAlertBegan() async {
        let (model, _) = await open(), now = Date()
        for (ago, hours) in [(600.0, 1.0), (3600, 24), (80_000, 168), (500_000, 168), (600_000, 720)] {
            model.openHistory("system", since: now.addingTimeInterval(-ago), now: now); XCTAssertEqual(model.historyHours, hours, "\(ago)"); XCTAssertEqual(model.destination, .history)
        }
    }
}

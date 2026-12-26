import XCTest
import AppKit
import SwiftUI
import CryptoKit
@testable import AmidCore
@testable import AmidApp

@MainActor
final class FakeNotifier: AlertNotifier {
    var shown: Set<String> = [], requests = 0, allows = true
    var whileAdding: (() async -> Void)?
    func requestAuthorization() async throws -> Bool { requests += 1; return allows }
    func isAuthorized() async -> Bool { allows }
    func add(id: String, title: String, body: String) async throws { await whileAdding?(); shown.insert(id) }
    func withdraw(_ ids: [String]) { shown.subtract(ids) }
    func delivered() async -> [String] { Array(shown) }
    func withdrawAll() { shown.removeAll() }
}

final class TrustFixTests: XCTestCase {
    private func location() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-trust-" + UUID().uuidString) }
    private func event(_ entity: String = "fixture.app", category: String = "appCPU", recovered: Bool = false, interrupted: Bool = false) throws -> AlertEvent {
        let now = Date().timeIntervalSinceReferenceDate
        return try JSONDecoder().decode(AlertEvent.self, from: Data("""
        {"id":"\(UUID().uuidString)","category":"\(category)","entityID":"\(entity)","title":"Fixture","detail":"Synthetic","startedAt":\(now),"updatedAt":\(now),\(recovered ? "\"recoveredAt\":\(now)," : "")"notificationEligible":true,"observationSuspended":\(interrupted)}
        """.utf8))
    }
    private func sample(_ time: Date) -> Snapshot {
        var value = Snapshot(timestamp: time, processes: [
            ProcessSample(identity: .init(bootID: "b", pid: 9, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/x", name: "Editor", cpuPercent: 10,
                          memoryBytes: 1, applicationID: "bundle:/Applications/Editor.app", applicationName: "Editor", groupingReason: "fixture")
        ], cadence: 5, expectedCadence: 5, availability: .available)
        value.system.cpuPercent = 10
        return value
    }

    @MainActor
    func testNotificationsLeaveWithTheirAlerts() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), notifier = FakeNotifier()
        let model = AppModel(store: store, arguments: ["Amid"], notifier: notifier)
        model.settings.retention = .week; await model.saveSettings()
        let app = try event(), disk = try event("startup", category: "diskCapacity"), pressure = try event("system", category: "memoryPressure")
        await store.recordAlerts([app, disk, pressure]); await model.refreshHistoryPresentation()
        for value in [app, disk, pressure] { await model.deliver(value) }
        XCTAssertEqual(notifier.shown.count, 3)
        model.dismissAlert(pressure)
        XCTAssertEqual(notifier.shown, [app.id.uuidString, disk.id.uuidString], "Dismissing removes that notification")
        model.settings.excludedApplications = ["fixture.app"]; await model.saveSettings()
        XCTAssertEqual(notifier.shown, [disk.id.uuidString], "An excluded app's name leaves Notification Center")
        await model.clearHistory()
        XCTAssertEqual(notifier.shown, [])
    }

    @MainActor
    func testANotificationStillBeingDeliveredIsWithdrawn() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        for change in 0..<3 {
            let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), notifier = FakeNotifier()
            let model = AppModel(store: store, arguments: ["Amid"], notifier: notifier)
            model.settings.retention = .week; await model.saveSettings()
            let value = try event()
            notifier.whileAdding = {
                switch change {
                case 0: await model.clearHistory()
                case 1: model.settings.excludedApplications = ["fixture.app"]; await model.saveSettings()
                default: model.dismissAlert(value)
                }
            }
            await model.deliver(value)
            XCTAssertEqual(notifier.shown, [], "case \(change)")
            await model.clearHistory(); try? FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor
    func testLockingWithoutSavedHistoryTakesNotificationsWithIt() async throws {
        for (retention, kept) in [(HistoryRetention.week, 2), (.off, 0)] {
            let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
            let notifier = FakeNotifier(), model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), arguments: ["Amid"], notifier: notifier)
            model.settings.retention = retention; await model.saveSettings()
            await model.deliver(try event())
            notifier.whileAdding = { await model.setSuspension("screen", enabled: true) }
            await model.deliver(try event())
            XCTAssertEqual(notifier.shown.count, kept, "\(retention)")
        }
    }

    @MainActor
    func testAQuickUnlockDoesNotSkipWhatALockMustForget() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), notifier = FakeNotifier()
        let model = AppModel(store: store, arguments: ["Amid"], notifier: notifier)
        model.settings.retention = .off; await model.saveSettings(); await store.ingest(sample(Date())); model.settings.paused = true
        let alert = try event(); await store.recordAlerts([alert]); await model.refreshHistoryPresentation(); XCTAssertEqual(model.alertEvents.count, 1)
        await model.deliver(try event()); model.selectedAgentID = "agent"; model.snapshot = sample(Date()); model.selectedGroupID = "bundle:/Applications/Editor.app"
        let lock = Task { await model.setSuspension("screen", enabled: true) }
        await Task.yield(); await model.setSuspension("screen", enabled: false); await lock.value
        XCTAssertEqual(notifier.shown, []); XCTAssertNil(model.selectedAgentID)
        XCTAssertTrue(model.snapshot.processes.isEmpty); XCTAssertNil(model.selectedGroupID); XCTAssertTrue(model.alertEvents.isEmpty)
        let state = await store.state(); XCTAssertTrue(state.recentSnapshots.isEmpty)
    }

    @MainActor
    func testALockForgetsAlertsEvenBeforeTurningHistoryOffIsSaved() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .week; await model.saveSettings(); await store.recordAlerts([try event()])
        model.settings.retention = .off; model.settings.paused = true
        await model.setSuspension("screen", enabled: true)
        let state = await store.state(); XCTAssertEqual(state.settings.retention, .week); XCTAssertTrue(state.alerts.isEmpty); XCTAssertTrue(model.alertEvents.isEmpty)
    }

    @MainActor
    func testTurningHistoryOffLateInAPauseForgetsAtOnce() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), arguments: ["Amid"]), now = Date()
        model.settings.retention = .week; await model.saveSettings(); model.snapshot = sample(now.addingTimeInterval(-905)); model.settings.paused = true; model.selectedAgentID = "agent"
        await model.expireMemoryHistory(now: now); XCTAssertEqual(model.snapshot.availability, .stale); XCTAssertNotNil(model.selectedAgentID)
        model.settings.retention = .off; model.selectedGroupID = "group"
        await model.expireMemoryHistory(now: now.addingTimeInterval(5)); XCTAssertNil(model.selectedAgentID); XCTAssertNil(model.selectedGroupID)
    }

    @MainActor
    func testAnUnlockDuringALockMeasuresOnceAndKeepsIt() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .off; await model.saveSettings()
        for _ in 0..<3 {
            let lock = Task { await model.setSuspension("screen", enabled: true) }
            await Task.yield(); await model.setSuspension("screen", enabled: false); await lock.value
            let state = await store.state(); XCTAssertEqual(state.recentSnapshots.count, 1); XCTAssertFalse(model.snapshot.processes.isEmpty)
        }
    }

    @MainActor
    func testExcludingAnAppStopsANotificationAlreadyOnItsWay() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let notifier = FakeNotifier(), model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), arguments: ["Amid"], notifier: notifier)
        model.settings.retention = .week; await model.saveSettings()
        // Both measured before the exclusion, which has not been saved yet.
        let pressure = try event("system", category: "memoryPressure"), before = model.notificationEpoch
        notifier.whileAdding = { model.settings.excludedApplications = ["fixture.app"] }
        await model.deliver(pressure, epoch: before); XCTAssertEqual(notifier.shown, [])
        notifier.whileAdding = nil; await model.deliver(pressure, epoch: before); XCTAssertEqual(notifier.shown, [])
    }

    @MainActor
    func testWithHistoryOffALongPauseForgetsAlertsAndTheirNotifications() async throws {
        for (retention, kept) in [(HistoryRetention.week, 1), (.off, 0)] {
            let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
            let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), notifier = FakeNotifier()
            let model = AppModel(store: store, arguments: ["Amid"], notifier: notifier), now = Date()
            model.settings.retention = retention; await model.saveSettings()
            let value = try event(); await store.recordAlerts([value]); await model.refreshHistoryPresentation(); await model.deliver(value)
            // The last sample before the pause failed.
            model.snapshot = Snapshot(timestamp: now, cadence: 5, expectedCadence: 5, availability: .unavailable); model.settings.paused = true; model.selectedAgentID = "agent"
            await model.expireMemoryHistory(now: now.addingTimeInterval(880)); XCTAssertEqual(notifier.shown.count, 1); XCTAssertNotNil(model.selectedAgentID)
            await model.expireMemoryHistory(now: now.addingTimeInterval(910))
            XCTAssertEqual(notifier.shown.count, kept, "\(retention)"); XCTAssertEqual(model.selectedAgentID == nil, kept == 0)
            let state = await store.state(); XCTAssertEqual(state.alerts.count, kept); XCTAssertEqual(model.alertEvents.count, kept)
        }
    }

    @MainActor
    func testAlertsHonorANewExclusionBeforeHistoryDoes() async throws {
        // An alert measured in between would name the app, and History would take it for a later one.
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), model = AppModel(store: store, arguments: ["Amid"]), engine = model.alerts
        model.settings.retention = .week; await model.saveSettings()
        for round in 0..<12 {
            let app = "fixture.\(round)"
            let watcher = Task.detached { () -> Bool in
                for _ in 0..<20000 { if await store.metadata().settings.excludedApplications.contains(app) { return await engine.settings.excludedApplications.contains(app) }; await Task.yield() }
                return false
            }
            await Task.yield(); model.settings.excludedApplications.insert(app); await model.saveSettings()
            let ready = await watcher.value; XCTAssertTrue(ready, app)
        }
    }

    @MainActor
    func testVerificationLaunchesNeverTouchNotifications() async throws {
        let notifier = FakeNotifier(); notifier.shown = ["real"]
        let model = AppModel(arguments: ["Amid", "--verification"], notifier: notifier)
        await model.clearHistory(); await model.deliver(try event())
        XCTAssertEqual(notifier.shown, ["real"], "They share the installed app's identity")
    }

    @MainActor
    func testOnlyObservedAlertsAreCounted() throws {
        let model = AppModel(arguments: ["Amid"])
        model.alertEvents = [try event(), try event(recovered: true), try event(interrupted: true)]
        XCTAssertEqual(model.openAlertCount, 1)
    }

    @MainActor
    func testPausedMenuBarShowsNoOldNumbersAndTheySoonExpire() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), arguments: ["Amid"])
        model.settings.retention = .week; model.settings.numericMenuMetric = "both"
        let now = Date()
        model.snapshot = sample(now); model.snapshot.system.memory.pressure = .critical
        XCTAssertEqual(model.menuSymbol, "exclamationmark.triangle"); XCTAssertNotEqual(model.menuTitle, "—")
        model.settings.paused = true
        XCTAssertEqual(model.menuTitle, "—"); XCTAssertEqual(model.menuSymbol, "pause.circle"); XCTAssertEqual(model.menuAccessibilityValue, "Monitoring paused")
        model.settings.numericMenuMetric = "none"; XCTAssertEqual(model.menuTitle, "", "Icon only stays icon only")
        model.selectedGroupID = "kept"
        await model.expireMemoryHistory(now: now.addingTimeInterval(890)); XCTAssertEqual(model.snapshot.processes.count, 1)
        await model.expireMemoryHistory(now: now.addingTimeInterval(901))
        XCTAssertTrue(model.snapshot.processes.isEmpty); XCTAssertEqual(model.snapshot.availability, .stale)
        XCTAssertEqual(model.selectedGroupID, "kept", "Saved history of the selection is still valid")
    }

    @MainActor
    func testAChangeThatDeletesHistoryWaitsForAnAnswer() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        let model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .week; await model.saveSettings()
        let exclusion = AppModel.exclusion("bundle:/Applications/Editor.app", projects: false, excluded: true)
        let nothingSaved = await model.changeOrAsk { $0.retention = .month }
        XCTAssertNil(nothingSaved); XCTAssertEqual(model.settings.retention, .month, "Nothing to lose, so no question")
        await store.ingest(sample(Date()))
        let answer = await model.changeOrAsk(exclusion)
        let pending = try XCTUnwrap(answer)
        XCTAssertEqual(model.settings.excludedApplications, [], "Unchanged until confirmed; quitting now deletes nothing")
        let message = PendingHistoryDeletion.message(pending.impact)
        XCTAssertTrue(message.contains("1 saved app"), message); XCTAssertTrue(message.contains("can't be undone"), message)
        XCTAssertFalse(message.contains("totals"), "The reason for totals appears only when totals go: " + message)
        var wide = pending.impact; wide.projects = 2; wide.quietProcesses = true
        XCTAssertTrue(PendingHistoryDeletion.message(wide).contains("totals")); XCTAssertTrue(PendingHistoryDeletion.message(wide).contains("2 saved projects"))
        let before = await store.entities().count; XCTAssertEqual(before, 2)
        model.change(pending.change)
        XCTAssertEqual(model.settings.excludedApplications, ["bundle:/Applications/Editor.app"])
        // The change saves in its own task.
        for _ in 0..<200 where await store.entities().count > 1 { try await Task.sleep(for: .milliseconds(10)) }
        let after = await store.entities().map(\.id); XCTAssertEqual(after, ["system"])
    }

    @MainActor
    func testRetryAfterAFailedSaveSavesInsteadOfReloading() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        final class Keys: HistoryKeyProvider, @unchecked Sendable {
            private let inner = EphemeralHistoryKeyProvider(), lock = NSLock(); private var locked = false
            func setLocked(_ value: Bool) { lock.withLock { locked = value } }
            func key() throws -> SymmetricKey { try inner.key() }
            func existingKey() throws -> SymmetricKey { if lock.withLock({ locked }) { throw HistoryStorageError.keychain(-25308) }; return try inner.existingKey() }
        }
        let keys = Keys(), store = HistoryStore(directory: directory, keyProvider: keys)
        let model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .week; await model.saveSettings()
        keys.setLocked(true)
        model.settings.aliases["fixture"] = "Unsaved"; await model.saveSettings()
        XCTAssertNotNil(model.storeError); XCTAssertTrue(model.storeReadable)
        keys.setLocked(false)
        await model.saveHistoryNow()
        XCTAssertNil(model.storeError); XCTAssertEqual(model.settings.aliases["fixture"], "Unsaved")
        let reloaded = HistoryStore(directory: directory, keyProvider: keys); await reloaded.load()
        let saved = await reloaded.metadata().settings.aliases["fixture"]; XCTAssertEqual(saved, "Unsaved")
    }

    @MainActor
    func testSaveNowNeverReloads() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        let model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .week; await model.saveSettings()
        // The automatic retry may have saved between the notice appearing and the click, or the click may be a second one.
        model.settings.aliases["fixture"] = "Only in memory"
        await model.saveHistoryNow()
        XCTAssertEqual(model.settings.aliases["fixture"], "Only in memory")
    }

    @MainActor
    func testRecoveredPreferencesCloseTheFirstRunChoice() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let keys = EphemeralHistoryKeyProvider(), saved = HistoryStore(directory: directory, keyProvider: keys)
        var settings = HistorySettings(); settings.retention = .month; await saved.updateSettings(settings)
        let model = AppModel(store: HistoryStore(directory: directory, keyProvider: keys), arguments: ["Amid"])
        model.showOnboarding = true
        await model.retryStore()
        XCTAssertEqual(model.settings.retention, .month)
        XCTAssertFalse(model.showOnboarding, "Answering it again would replace the saved retention and delete history without asking")
    }

    @MainActor
    func testAnAlertPurgedBeforeItsNotificationIsNeverShown() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let notifier = FakeNotifier(); var added = 0
        let model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), arguments: ["Amid"], notifier: notifier)
        notifier.whileAdding = { added += 1 }
        model.settings.retention = .week; await model.saveSettings()
        let purged = try event(), observed = model.notificationEpoch
        model.settings.retention = .off; await model.saveSettings()
        await model.deliver(purged, epoch: observed)
        let dismissed = try event(); model.dismissAlert(dismissed)
        await model.deliver(dismissed)
        XCTAssertEqual(added, 0)
    }

    @MainActor
    func testQuittingRightAfterAnExclusionStillWithdrawsItsNotification() async throws {
        let directory = location(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()), notifier = FakeNotifier()
        let model = AppModel(store: store, arguments: ["Amid"], notifier: notifier)
        model.settings.retention = .week; await model.saveSettings()
        let app = try event(), disk = try event("startup", category: "diskCapacity")
        await store.recordAlerts([app, disk])
        for value in [app, disk] { await model.deliver(value) }
        model.settings.excludedApplications = ["fixture.app"]
        await model.prepareToQuit()
        XCTAssertEqual(notifier.shown, [disk.id.uuidString])
        await model.notifications(true)
        XCTAssertEqual(notifier.requests, 0, "No permission prompt once quitting")
    }

    @MainActor
    func testChangingProjectRootsEndsStopPreviewsBeforeTheSave() async throws {
        let model = AppModel(arguments: ["Amid"])
        let before = await model.actions.observationGeneration
        model.settings.aliases["a"] = "b"
        await Task.yield(); let unrelated = await model.actions.observationGeneration; XCTAssertEqual(unrelated, before)
        model.settings.projectBoundaries = ["/tmp/root"]
        for _ in 0..<100 where await model.actions.observationGeneration == before { try await Task.sleep(for: .milliseconds(5)) }
        let after = await model.actions.observationGeneration; XCTAssertGreaterThan(after, before)
    }

    @MainActor
    func testClosingTheWindowStopsDetailWorkAndReopeningResumesIt() {
        var visible: [Bool] = []
        let reader = WindowVisibilityReader.VisibilityView { visible.append($0) }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(reader)
        visible.removeAll()
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(visible, [false], "The single window keeps its view, so nothing else reports the close")
    }
}

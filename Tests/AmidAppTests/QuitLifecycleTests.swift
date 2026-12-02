import XCTest
import CryptoKit
@testable import AmidApp
@testable import AmidCore

/// Once quit begins, the store has been flushed and its RAM cleared; nothing may sample or ingest again.
final class QuitLifecycleTests: XCTestCase {
    /// A Keychain that can be locked: reads fail as they do while the login keychain is unavailable.
    private final class LockableKeyProvider: HistoryKeyProvider, @unchecked Sendable {
        private let inner = EphemeralHistoryKeyProvider(), lock = NSLock()
        private var locked = false
        func setLocked(_ value: Bool) { lock.withLock { locked = value } }
        private func check() throws { if lock.withLock({ locked }) { throw HistoryStorageError.keychain(-25308) } }
        func key() throws -> SymmetricKey { try check(); return try inner.key() }
        func existingKey() throws -> SymmetricKey { try check(); return try inner.existingKey() }
    }

    @MainActor
    func testClearAfterTheKeychainUnlocksKeepsSavedPreferences() async throws {
        let legacy = "bundle:/Library/Developer/CoreSimulator/Volumes/iOS/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/Applications/Owned.app"
        let stored = HistorySettings(retention: .month, aliases: ["app:owned.a": "Owned alias"], excludedApplications: ["owned.x", legacy])
        var saved = stored; saved.excludedApplications = ["owned.x", "simruntime:iOS 27.2.simruntime"]
        var differentDraft = HistorySettings(); differentDraft.retention = .day
        // The second draft already equals the recovered preferences; onboarding still closes.
        for draft in [differentDraft, saved] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let provider = LockableKeyProvider()
            let first = HistoryStore(directory: directory, keyProvider: provider); await first.updateSettings(stored); await first.flush()
            provider.setLocked(true)
            let store = HistoryStore(directory: directory, keyProvider: provider)
            let model = AppModel(store: store, arguments: ["Amid"])
            await model.retryStore()
            XCTAssertNotNil(model.storeError); XCTAssertNil(model.settings.retention)
            // Onboarding choices made while the store is unavailable are never saved over the manifest.
            model.showOnboarding = true
            model.settings = draft; await model.saveSettings()
            provider.setLocked(false)
            await model.clearHistory()
            XCTAssertEqual(model.settings, saved, "Recovered preferences are migrated like an import.")
            XCTAssertFalse(model.showOnboarding)
            let reloaded = HistoryStore(directory: directory, keyProvider: provider); await reloaded.load()
            let metadata = await reloaded.metadata()
            XCTAssertNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, 0)
            XCTAssertEqual(metadata.settings, saved, "Clear keeps the preferences that became readable.")
        }
    }

    @MainActor
    func testAnOrdinaryClearLeavesPendingPreferencesAlone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"])
        await model.retryStore()
        // Pause pressed while Clear runs: its save has not reached the store yet.
        model.settings.paused = true
        await model.clearHistory()
        XCTAssertTrue(model.settings.paused, "Clear adopts preferences only when it recovered them.")
    }

    @MainActor
    func testClearAfterAFailedSaveKeepsTheNewerPreferences() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        final class DiskFull: @unchecked Sendable {
            private let lock = NSLock(); private var full = false
            func set(_ value: Bool) { lock.withLock { full = value } }
            func observe(_ stage: HistoryCommitStage) throws { if lock.withLock({ full }) { throw CocoaError(.fileWriteOutOfSpace) } }
        }
        let provider = EphemeralHistoryKeyProvider(), disk = DiskFull()
        let store = HistoryStore(directory: directory, keyProvider: provider, commitObserver: { try disk.observe($0) })
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"])
        await model.retryStore()
        disk.set(true)
        model.settings.excludedApplications = ["owned.private"]; await model.saveSettings()
        XCTAssertNotNil(model.storeError, "The exclusion could not be saved.")
        disk.set(false)
        await model.clearHistory()
        // The exclusion stays in effect and reaches disk; Clear never falls back to the older manifest.
        XCTAssertEqual(model.settings.excludedApplications, ["owned.private"])
        let reloaded = HistoryStore(directory: directory, keyProvider: provider); await reloaded.load()
        let metadata = await reloaded.metadata()
        XCTAssertNil(metadata.error); XCTAssertEqual(metadata.settings.excludedApplications, ["owned.private"])
    }

    @MainActor
    func testRefreshDoesNotSampleOnceQuitBegins() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .week
        await model.prepareToQuit()
        await model.refresh()
        let state = await store.state()
        XCTAssertTrue(state.recentSnapshots.isEmpty, "No snapshot reaches the store after quit begins.")
        XCTAssertTrue(model.snapshot.processes.isEmpty)
    }

    @MainActor
    func testQuitCommitsAPendingPreferenceAndLaterSavesStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: directory, keyProvider: provider)
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"])
        await model.retryStore()
        XCTAssertFalse(model.settingsLoading)
        // A preference changed just before quit, whose save has not reached the store, is committed with the final flush.
        model.settings.aliases["app:owned.pending"] = "Pending alias"
        await model.prepareToQuit()
        model.settings.aliases["app:owned.late"] = "Late alias"
        await model.saveSettings()
        let reloaded = HistoryStore(directory: directory, keyProvider: provider); await reloaded.load()
        let saved = await reloaded.metadata().settings
        XCTAssertEqual(saved.aliases["app:owned.pending"], "Pending alias")
        XCTAssertNil(saved.aliases["app:owned.late"], "Nothing is saved once quit begins.")
        let live = await store.metadata().settings
        XCTAssertNil(live.aliases["app:owned.late"])
    }

    @MainActor
    func testAnExclusionChangeDropsPurgedOpenAlertsFromTheEngine() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"])
        await model.retryStore()
        let now = Date()
        func alert(_ entity: String) -> AlertEvent {
            AlertEvent(id: UUID(), category: .appCPU, entityID: entity, title: "Sustained CPU", detail: "Owned", startedAt: now, updatedAt: now, recoveredAt: nil, notificationEligible: false)
        }
        let hidden = alert("owned.private"), shown = alert("owned.public")
        await store.recordAlerts([hidden, shown]); await model.alerts.restore(events: [hidden, shown])
        model.settings.excludedApplications = ["owned.private"]
        await model.saveSettings()
        // Otherwise a later observation of the re-included app would revive the purged event with its old start.
        let engine = await model.alerts.events().map(\.id), kept = await store.metadata().alerts.map(\.id)
        XCTAssertEqual(kept, [shown.id]); XCTAssertEqual(engine, [shown.id])
    }
}

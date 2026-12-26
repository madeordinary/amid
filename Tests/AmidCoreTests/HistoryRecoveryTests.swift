import XCTest
import CryptoKit
@testable import AmidCore

/// A write or key read that fails must not end recording, lose committed rows, count time twice or keep excluded data.
final class HistoryRecoveryTests: XCTestCase, @unchecked Sendable {
    /// Fails chosen commit stages while broken, like a full disk.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock(); private var failing: Set<HistoryCommitStage> = [], allowed = 0
        /// Fails these stages, after letting `allowed` of them through.
        func fail(_ stages: Set<HistoryCommitStage>, after allowed: Int = 0) { lock.withLock { failing = stages; self.allowed = allowed } }
        func observe(_ stage: HistoryCommitStage) throws {
            let fails = lock.withLock { () -> Bool in
                guard failing.contains(stage) else { return false }
                if allowed > 0 { allowed -= 1; return false }
                return true
            }
            if fails { throw CocoaError(.fileWriteOutOfSpace) }
        }
    }
    private final class Keys: HistoryKeyProvider, @unchecked Sendable {
        private let inner = EphemeralHistoryKeyProvider(), lock = NSLock(); private var locked = false, made = 0
        func setLocked(_ value: Bool) { lock.withLock { locked = value } }
        var created: Int { lock.withLock { made } }
        func key() throws -> SymmetricKey { lock.withLock { made += 1 }; return try inner.key() }
        func existingKey() throws -> SymmetricKey { if lock.withLock({ locked }) { throw HistoryStorageError.keychain(-25308) }; return try inner.existingKey() }
    }
    private let app = "bundle:/Applications/Editor.app", project = "/Users/me/work/site"
    private var directory = URL(fileURLWithPath: "/")
    override func setUp() { directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-recovery-" + UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func start(hoursAgo: Double = 0.25) -> Date { Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 - hoursAgo * 3600) }
    private func ingest(_ store: HistoryStore, _ start: Date, seconds: ClosedRange<Int>) async {
        for offset in stride(from: seconds.lowerBound, through: seconds.upperBound, by: 5) {
            var sample = Snapshot(timestamp: start.addingTimeInterval(Double(offset)), processes: [
                ProcessSample(identity: .init(bootID: "b", pid: 9, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/x", name: "Editor",
                              cpuPercent: 10, memoryBytes: 1024, memoryMethod: .footprint, projectPath: project, applicationID: app, applicationName: "Editor", groupingReason: "fixture"),
                ProcessSample(identity: .init(bootID: "b", pid: 10, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/y", name: "quietd",
                              cpuPercent: 0.1, memoryBytes: 1024, memoryMethod: .footprint, applicationID: "executable:/usr/libexec/quietd", applicationName: "quietd", groupingReason: "fixture")
            ], cadence: 5, expectedCadence: 5, availability: .available)
            sample.system.cpuPercent = 10
            await store.ingest(sample)
        }
    }
    private func reload(_ keys: any HistoryKeyProvider) async -> (rows: [HistoryAggregate], state: HistoryState) {
        let store = HistoryStore(directory: directory, keyProvider: keys); await store.load()
        let state = await store.state()
        return (state.aggregates.filter { $0.entityID == "system" }.sorted { $0.start < $1.start }, state)
    }
    private func covered(_ rows: [HistoryAggregate]) -> Double { rows.reduce(0) { $0 + $1.observedSeconds + $1.gapSeconds } }

    func testLostMinutesBecomeOneGapAndRecordingResumesOnItsOwn() async throws {
        let keys = Keys(), disk = Disk(), t = start()
        let store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        await store.updateSettings(.init(retention: .week), now: t)
        await ingest(store, t, seconds: 0...55)
        disk.fail([.generationWritten])
        // Minute 0 (all but its first, committed sample), then minute 1, cannot be written.
        await ingest(store, t, seconds: 60...175)
        var metadata = await store.metadata()
        XCTAssertNotNil(metadata.error); XCTAssertTrue(metadata.readable, "Only saving fails; saved history stays usable")
        let query = await store.history(entityID: "system", since: t, until: t.addingTimeInterval(600)); XCTAssertNil(query.error)
        disk.fail([])
        await ingest(store, t, seconds: 180...235)
        metadata = await store.metadata(); XCTAssertNil(metadata.error, "The next minute commit clears it without a restart")
        await store.flush()
        let (rows, state) = await reload(keys)
        XCTAssertNil(state.error)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.gapSeconds }, 120, accuracy: 0.001, "From the last saved sample (0 s) to the next one that was saved (120 s)")
        XCTAssertEqual(covered(rows), 240, accuracy: 0.001, "Every second is observed or a gap, never both")
        XCTAssertEqual(state.recentSnapshots.count, 0)
    }

    func testABrandNewStoreKeepsItsFirstMinuteWhenTheFirstSaveFails() async throws {
        let keys = Keys(), disk = Disk(), t = start()
        let store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        disk.fail([.generationWritten, .generationsDurable])
        await store.updateSettings(.init(retention: .week), now: t)
        await ingest(store, t, seconds: 0...55)
        disk.fail([])
        await ingest(store, t, seconds: 60...115); await store.flush()
        let (rows, state) = await reload(keys)
        XCTAssertNil(state.error); XCTAssertEqual(rows.reduce(0) { $0 + $1.gapSeconds }, 0); XCTAssertEqual(covered(rows), 120, accuracy: 0.001)
    }

    func testRestartRecordsTheUnobservedTimeAndNeverOverwritesAnUnreadableMinute() async throws {
        let keys = Keys(), t = start()
        let first = HistoryStore(directory: directory, keyProvider: keys)
        await first.updateSettings(.init(retention: .week), now: t); await ingest(first, t, seconds: 0...20); await first.flush()
        let second = HistoryStore(directory: directory, keyProvider: keys); await second.load()
        keys.setLocked(true)
        await ingest(second, t, seconds: 25...25)
        let blocked = await second.metadata(); XCTAssertNotNil(blocked.error); XCTAssertTrue(blocked.readable)
        keys.setLocked(false)
        await ingest(second, t, seconds: 30...30); await second.flush()
        let (rows, state) = await reload(keys)
        XCTAssertNil(state.error); XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].samples, 6, "The five committed samples survive")
        XCTAssertEqual(rows[0].gapSeconds, 10, accuracy: 0.001); XCTAssertEqual(rows[0].observedSeconds, 25, accuracy: 0.001)
    }

    func testAQuickRelaunchIsAGapAndTurningHistoryOffForgetsIt() async throws {
        let keys = Keys(), t = start()
        let first = HistoryStore(directory: directory, keyProvider: keys)
        await first.updateSettings(.init(retention: .week), now: t); await ingest(first, t, seconds: 0...10); await first.flush()
        let second = HistoryStore(directory: directory, keyProvider: keys); await second.load()
        await ingest(second, t, seconds: 20...20); await second.flush()
        let relaunched = await reload(keys).rows
        XCTAssertEqual(relaunched.first?.gapSeconds ?? 0, 10, accuracy: 0.001, "Ten seconds without Amid are not observed, however short")
        let third = HistoryStore(directory: directory, keyProvider: keys); await third.load()
        await third.updateSettings(.init(retention: .off), now: t.addingTimeInterval(30)); await third.updateSettings(.init(retention: .week), now: t.addingTimeInterval(40))
        await ingest(third, t, seconds: 300...300); await third.flush()
        let rows = await reload(keys).rows
        XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows[0].gapSeconds, 0, "Nothing saved remains for a gap to follow")
    }

    func testAMissingKeyIsNeverReplacedWhileAManifestExists() async throws {
        let keys = Keys(), t = start()
        let store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...30); await store.flush()
        let created = keys.created
        keys.setLocked(true)
        await ingest(store, t, seconds: 35...125); await store.flush()
        let failed = await store.metadata(); XCTAssertNotNil(failed.error); XCTAssertTrue(failed.readable)
        let query = await store.history(entityID: "system", since: t.addingTimeInterval(-60), until: t.addingTimeInterval(600))
        XCTAssertNotNil(query.error, "Unreadable now, and said so"); let after = await store.metadata(); XCTAssertTrue(after.readable)
        XCTAssertEqual(keys.created, created)
        keys.setLocked(false); await store.flush()
        let state = await reload(keys).state; XCTAssertNil(state.error); XCTAssertFalse(state.aggregates.isEmpty)
    }

    func testAFailedRollupCountsNothingTwice() async throws {
        let keys = Keys(), disk = Disk(), t = start(hoursAgo: 26)
        let store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...175); await store.flush()
        disk.fail([.generationWritten])
        await ingest(store, t, seconds: 90_000...90_000)
        disk.fail([])
        await ingest(store, t, seconds: 90_060...90_120); await store.flush()
        let (rows, state) = await reload(keys)
        XCTAssertNil(state.error)
        let old = rows.filter { $0.start < t.addingTimeInterval(3600) }
        XCTAssertTrue(old.allSatisfy { $0.resolution == 3600 }); XCTAssertEqual(old.reduce(0) { $0 + $1.samples }, 36)
        XCTAssertEqual(covered(old), 180, accuracy: 0.001)
    }

    func testAnExclusionThatCannotBeWrittenIsNotCommittedUntilItsRowsAreGone() async throws {
        let keys = Keys(), disk = Disk(), t = start()
        let store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...125); await store.flush()
        disk.fail([.generationWritten])
        await store.updateSettings(.init(retention: .week, excludedApplications: [app]), now: t.addingTimeInterval(130))
        await store.flush()
        let pending = await reload(keys).state
        XCTAssertEqual(pending.settings.excludedApplications, [], "The old manifest still stands: no commit lists excluded rows as allowed")
        disk.fail([]); await store.flush()
        let state = await reload(keys).state
        XCTAssertNil(state.error); XCTAssertEqual(state.settings.excludedApplications, [app])
        XCTAssertEqual(Set(state.aggregates.map(\.entityID)), ["system"], "The app, the project total and Other are gone")
    }

    func testMeasurementsAfterAPendingExclusionAreKept() async throws {
        let keys = Keys(), t = start(), store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...125); await store.flush()
        keys.setLocked(true)
        await store.updateSettings(.init(retention: .week, excludedApplications: [app]), now: t.addingTimeInterval(130))
        let working = await store.history(entityID: "app:" + app, since: t.addingTimeInterval(120), until: t.addingTimeInterval(120)).points
        XCTAssertTrue(working.isEmpty, "The current minute drops the excluded app at once")
        await ingest(store, t, seconds: 135...175)
        keys.setLocked(false)
        await ingest(store, t, seconds: 180...200); await store.flush()
        let state = await reload(keys).state
        XCTAssertNil(state.error); XCTAssertEqual(Set(state.aggregates.map(\.entityID)), ["system", "other"])
        XCTAssertEqual(state.aggregates.filter { $0.entityID == "other" }.reduce(0) { $0 + $1.samples }, 14, "Recorded without the app, so nothing in them needs deleting")
    }

    func testTwoPendingExclusionsAreFinishedInOnePassThatKeepsLaterMeasurements() async throws {
        let keys = Keys(), disk = Disk(), t = start()
        let store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...125); await store.flush()
        disk.fail([.generationWritten])
        await store.updateSettings(.init(retention: .week, excludedApplications: [app]), now: t.addingTimeInterval(126))
        await store.updateSettings(.init(retention: .week, excludedApplications: [app, "executable:/usr/libexec/other"]), now: t.addingTimeInterval(128))
        await ingest(store, t, seconds: 135...175)
        // Room for the three saved minutes, and then none until the next minute has started.
        disk.fail([.generationWritten], after: 3)
        await ingest(store, t, seconds: 180...185)
        disk.fail([])
        await ingest(store, t, seconds: 190...200); await store.flush()
        let state = await reload(keys).state
        XCTAssertNil(state.error); XCTAssertEqual(Set(state.aggregates.map(\.entityID)), ["system", "other"])
        XCTAssertEqual(state.aggregates.filter { $0.entityID == "other" }.reduce(0) { $0 + $1.samples }, 14, "Recorded after both changes, so neither deletes it")
    }

    func testAMinuteReadBackDuringAPendingExclusionLeavesOutWhatItDeletes() async throws {
        let keys = Keys(), disk = Disk(), t = start()
        let first = HistoryStore(directory: directory, keyProvider: keys)
        await first.updateSettings(.init(retention: .week), now: t); await ingest(first, t, seconds: 0...20); await first.flush()
        let second = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) }); await second.load()
        disk.fail([.generationWritten])
        await second.updateSettings(.init(retention: .week, excludedApplications: [app]), now: t.addingTimeInterval(22))
        await ingest(second, t, seconds: 25...30)
        disk.fail([]); await second.flush()
        let state = await reload(keys).state
        XCTAssertNil(state.error); XCTAssertEqual(state.settings.excludedApplications, [app])
        XCTAssertEqual(Set(state.aggregates.map(\.entityID)), ["system", "other"])
        XCTAssertEqual(state.aggregates.first { $0.entityID == "other" }?.samples, 2, "Only what was recorded after the change")
    }

    func testDamagedHistoryIsReportedWhileAnExclusionIsPending() async throws {
        let keys = Keys(), t = start(), store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...125); await store.flush()
        keys.setLocked(true)
        await store.updateSettings(.init(retention: .week, excludedApplications: [app]), now: t.addingTimeInterval(130))
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasPrefix("bucket-") {
            try Data("damaged".utf8).write(to: directory.appendingPathComponent(name))
        }
        keys.setLocked(false); await store.flush()
        let metadata = await store.metadata(); XCTAssertFalse(metadata.readable, "Trying again every minute could never succeed")
    }

    func testADeletionThatCouldNotBeSavedIsRetriedWithoutNewSamples() async throws {
        for paused in [false, true] {
            let keys = Keys(), t = start(), store = HistoryStore(directory: directory, keyProvider: keys)
            await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...125); await store.flush()
            var value = HistorySettings(retention: paused ? .week : .off); value.paused = paused
            if paused { value.excludedApplications = [app] }
            keys.setLocked(true); await store.updateSettings(value, now: t.addingTimeInterval(130))
            let failed = await store.metadata(); XCTAssertNotNil(failed.error)
            await store.expireRecent(now: t.addingTimeInterval(135))
            keys.setLocked(false)
            await store.expireRecent(now: t.addingTimeInterval(140))
            let tooSoon = await store.metadata(); XCTAssertNotNil(tooSoon.error, "Once a minute")
            await store.expireRecent(now: t.addingTimeInterval(190))
            let metadata = await store.metadata(); XCTAssertNil(metadata.error)
            // A crash now must not bring anything back.
            let state = await reload(keys).state
            XCTAssertEqual(state.settings, value); XCTAssertEqual(Set(state.aggregates.map(\.entityID)), paused ? ["system"] : [])
            if !paused { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("bucket-") }, []) }
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testAKeyIsNeverCreatedOnceMeasurementsAreWritten() async throws {
        let keys = Keys(), disk = Disk(), t = start()
        let store = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { try disk.observe($0) })
        disk.fail([.generationsDurable])
        await store.updateSettings(.init(retention: .week), now: t); await ingest(store, t, seconds: 0...60)
        let created = keys.created
        await ingest(store, t, seconds: 65...180)
        _ = await store.history(entityID: "system", since: t, until: t.addingTimeInterval(180))
        XCTAssertEqual(keys.created, created, "Those files need the key they were written with, manifest or not")
        disk.fail([]); await store.flush()
        let state = await reload(keys).state; XCTAssertNil(state.error); XCTAssertFalse(state.aggregates.isEmpty)
    }

    func testAGapNeverOutlivesRetentionOrFollowsAWrongClock() async throws {
        let keys = Keys(), old = start(hoursAgo: 240), t = start()
        let first = HistoryStore(directory: directory, keyProvider: keys)
        await first.updateSettings(.init(retention: .month), now: old); await ingest(first, old, seconds: 0...10); await first.flush()
        let second = HistoryStore(directory: directory, keyProvider: keys); await second.load()
        await second.updateSettings(.init(retention: .day), now: t)
        await ingest(second, t, seconds: 0...10); await second.flush()
        var rows = await reload(keys).rows
        XCTAssertEqual(rows.reduce(0) { $0 + $1.gapSeconds }, 0, "Nothing saved remains for a gap to follow")
        // The clock was two hours behind when Amid started, and was corrected before the first sample.
        let behind = HistoryStore(directory: directory, keyProvider: keys, commitObserver: { _ in }, loadReferenceDate: t.addingTimeInterval(-7200))
        await behind.load(); await ingest(behind, t, seconds: 25...25); await behind.flush()
        rows = await reload(keys).rows
        XCTAssertEqual(rows.reduce(0) { $0 + $1.gapSeconds }, 15, accuracy: 0.001)
    }

    func testAnInterruptedCommitThatEvictedRowsLeavesALoadableStore() async throws {
        for stage in [HistoryCommitStage.manifestDurable, .catalogDurable, .generationsDurable] {
            let keys = Keys(), disk = Disk(), t = start()
            let store = HistoryStore(directory: directory, keyProvider: keys, maxBytes: 6_000, commitObserver: { try disk.observe($0) })
            await store.updateSettings(.init(retention: .week), now: t)
            for minute in 0..<14 {
                disk.fail(minute % 3 == 2 ? [stage] : [])
                await ingest(store, t, seconds: (minute * 60)...(minute * 60 + 55))
            }
            disk.fail([]); await store.flush()
            let live = await store.metadata(); XCTAssertNil(live.error, "\(stage)"); XCTAssertTrue(live.shortenedByCap, "\(stage)")
            let (rows, state) = await reload(keys)
            XCTAssertNil(state.error, "\(stage)"); XCTAssertFalse(rows.isEmpty); XCTAssertLessThanOrEqual(state.storageBytes, 6_000)
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testDeletionImpactNamesExactlyWhatTheChangeRemoves() async throws {
        let keys = Keys(), t = start(hoursAgo: 30), store = HistoryStore(directory: directory, keyProvider: keys)
        await store.updateSettings(.init(retention: .week), now: t)
        var excluding = HistorySettings(retention: .week); excluding.excludedApplications = [app]
        let nothing = await store.deletionImpact(of: excluding, now: t); XCTAssertTrue(nothing.isEmpty, "Nothing is saved yet")
        await ingest(store, t, seconds: 0...60)
        let now = t.addingTimeInterval(61)
        let unchanged = await store.deletionImpact(of: .init(retention: .month, aliases: ["fixture": "Name"]), now: now); XCTAssertTrue(unchanged.isEmpty)
        var expected = HistoryDeletionImpact(); expected.applications = 1; expected.projects = 1; expected.quietProcesses = true
        let exclusion = await store.deletionImpact(of: excluding, now: now); XCTAssertEqual(exclusion, expected)
        let kept = await store.entities().count
        XCTAssertEqual(kept, 4, "Asking changes nothing")
        let shorter = await store.deletionImpact(of: .init(retention: .day), now: t.addingTimeInterval(90_000)); XCTAssertEqual(shorter.olderThan, .day)
        let recent = await store.deletionImpact(of: .init(retention: .day), now: now); XCTAssertTrue(recent.isEmpty)
        let off = await store.deletionImpact(of: .init(retention: .off), now: now); XCTAssertTrue(off.everything)
        await store.updateSettings(excluding, now: now)
        let left = await store.entities().map(\.id); XCTAssertEqual(left, ["system"])
        // Including it again cannot restore anything, and everything recorded without it stays true.
        await ingest(store, t, seconds: 65...70)
        let recorded = await store.entities().map(\.id)
        let include = await store.deletionImpact(of: .init(retention: .week), now: now); XCTAssertTrue(include.isEmpty)
        await store.updateSettings(.init(retention: .week), now: now)
        let after = await store.entities().map(\.id); XCTAssertEqual(after, recorded)
    }
}

final class HistoryRowScannerTests: XCTestCase {
    private func rows() -> [HistoryAggregate] {
        let names = ["plain", "braces }{][", "quote \" and \\", "\\\"entityID\\\":\\\"system\\\"", "\"entityID\":\"system\"", "emoji 🧪 é", "tab\tnew\nline", "ends with \\"]
        var values: [HistoryAggregate] = []
        for (index, name) in names.enumerated() {
            var row = HistoryAggregate(entityID: "app:bundle:/Applications/\(name).app", name: name, start: Date(timeIntervalSince1970: 60), resolution: 60)
            row.cpu.add(Double(index)); row.memory.add(1024); row.cadences = [2, 5]; row.memoryMethods = [.footprint]; row.pressureStates = [.normal]
            values.append(row)
        }
        values.append(HistoryAggregate(entityID: "system", name: "System", start: Date(timeIntervalSince1970: 60), resolution: 60))
        // Legacy generations can hold several rows of one entity.
        values.insert(HistoryAggregate(entityID: "system", name: "System", start: Date(timeIntervalSince1970: 60), resolution: 30), at: 2)
        return values
    }
    func testFastLookupEqualsFullDecodingForEveryEntity() throws {
        let values = rows()
        for sorted in [true, false] {
            let encoder = JSONEncoder(); if sorted { encoder.outputFormatting = [.sortedKeys] }
            let json = try encoder.encode(values), decoded = try JSONDecoder().decode([HistoryAggregate].self, from: json)
            for id in Set(values.map(\.entityID)) {
                let fast = try XCTUnwrap(HistoryRowScanner.rows(entityID: id, in: json), id)
                XCTAssertEqual(try encoder.encode(fast).count, try encoder.encode(decoded.filter { $0.entityID == id }).count, id)
                XCTAssertEqual(fast.map(\.id), decoded.filter { $0.entityID == id }.map(\.id)); XCTAssertEqual(fast.map(\.cpu.sum), decoded.filter { $0.entityID == id }.map(\.cpu.sum))
            }
            XCTAssertEqual(HistoryRowScanner.rows(entityID: "system", in: json)?.count, 2)
        }
    }
    func testAnythingUnexpectedFallsBackToFullDecoding() throws {
        let json = try JSONEncoder().encode(rows())
        XCTAssertNil(HistoryRowScanner.rows(entityID: "app:absent", in: json), "Membership said it is here, so absence is a doubt")
        XCTAssertNil(HistoryRowScanner.rows(entityID: "app:bundle:/Applications/plain", in: json), "A prefix is not a match")
        XCTAssertNil(HistoryRowScanner.rows(entityID: "system", in: Data()))
        XCTAssertNil(HistoryRowScanner.rows(entityID: "system", in: json.dropLast(400)))
        XCTAssertNil(HistoryRowScanner.rows(entityID: "system", in: Data("{\"entityID\":\"system\"}".utf8)))
        XCTAssertNil(HistoryRowScanner.rows(entityID: "system", in: Data("[{\"entityID\":\"system\"}]".utf8)), "Not a decodable row")
        let unescaped = JSONEncoder(); unescaped.outputFormatting = [.withoutEscapingSlashes]
        XCTAssertNil(HistoryRowScanner.rows(entityID: "app:bundle:/Applications/plain.app", in: try unescaped.encode(rows())), "Another encoder's escaping")
    }
}

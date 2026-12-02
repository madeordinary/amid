import XCTest
import CryptoKit
@testable import AmidCore

/// Quiet-entity folding, cadence bounds and the incrementally maintained entity directory.
final class HistoryFoldingTests: XCTestCase, @unchecked Sendable {
    private let mebibyte: UInt64 = 1024 * 1024
    private func location() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-folding-" + UUID().uuidString) }
    private func process(_ pid: Int32, _ applicationID: String, cpu: Double?, memory: UInt64?, project: String? = nil) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "owned-folding", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0),
                      executable: "/owned/fixture-\(pid)", name: "fixture-\(pid)", cpuPercent: cpu, memoryBytes: memory,
                      memoryMethod: memory == nil ? .unavailable : .footprint, projectPath: project,
                      applicationID: applicationID, applicationName: "Fixture \(pid)", groupingReason: "fixture")
    }
    private func snapshot(_ time: Date, _ processes: [ProcessSample], cadence: Double = 5) -> Snapshot {
        var value = Snapshot(timestamp: time, processes: processes, cadence: cadence, expectedCadence: cadence, availability: .available)
        value.system.cpuPercent = 10
        return value
    }
    private func rows(_ state: HistoryState, at start: Date) -> [String: HistoryAggregate] {
        Dictionary(uniqueKeysWithValues: state.aggregates.filter { $0.start == start && $0.resolution == 60 }.map { ($0.entityID, $0) })
    }
    private func minute(_ offset: Double = 0) -> Date { Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 + offset * 60) }

    func testUserAndBuiltInAppsProjectsAndSystemStayIndividualWhileQuietSystemGroupsFold() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute()
        // An empty-key alias must never be matched by sliced non-group IDs.
        await store.updateSettings(.init(retention: .week, aliases: ["": "Wrong alias"]), now: start)
        let kept = ["bundle:/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", "bundle:/System/Applications/Mail.app",
                    "bundle:/Applications/Editor.app", "bundle:/Users/owner/Applications/Tool.app"]
        var processes = kept.enumerated().map { process(Int32(10 + $0.offset), $0.element, cpu: 0.1, memory: 4 * mebibyte) }
        processes += [
            process(20, "bundle:/System/Library/CoreServices/Quiet.app", cpu: 0.2, memory: 20 * mebibyte),
            process(21, "bundle:/Library/Apple/System/Library/CoreServices/XProtect.app", cpu: 0.1, memory: 10 * mebibyte),
            process(22, "executable:/usr/libexec/quietd", cpu: 0.3, memory: nil),
            process(23, "executable:/usr/bin/node", cpu: 0.4, memory: 30 * mebibyte, project: "/Users/owner/work/site"),
            process(24, "process:owned-anonymous", cpu: nil, memory: 2 * mebibyte),
            process(30, "executable:/usr/libexec/busyd", cpu: 2.5, memory: 5 * mebibyte),
            process(31, "executable:/usr/libexec/larged", cpu: 0, memory: 100 * mebibyte),
            process(32, "bundle:/System/Library/CoreServices/Busy.app", cpu: 1.0, memory: mebibyte)
        ]
        await store.ingest(snapshot(start, processes))
        let state = await store.state(); XCTAssertNil(state.error)
        let stored = rows(state, at: start)
        let expected = Set(["system", "other", "project:/Users/owner/work/site", "app:executable:/usr/libexec/busyd",
                            "app:executable:/usr/libexec/larged", "app:bundle:/System/Library/CoreServices/Busy.app"] + kept.map { "app:" + $0 })
        XCTAssertEqual(Set(stored.keys), expected)
        let other = try XCTUnwrap(stored[HistoryEntityID.other])
        XCTAssertEqual(other.name, "Other quiet processes")
        XCTAssertEqual(other.cpu.sum, 0.2 + 0.1 + 0.3 + 0.4, accuracy: 1e-9)
        XCTAssertEqual(other.cpu.count, 1, "Folded groups are summed once per sample.")
        XCTAssertEqual(other.memory.sum, Double((20 + 10 + 30 + 2) * mebibyte))
        XCTAssertTrue(other.partial, "Unknown CPU or memory in any folded group marks the sum partial.")
        XCTAssertEqual(other.memoryMethods, [.footprint])
        XCTAssertEqual(stored["system"]?.name, "System")
        XCTAssertEqual(stored["project:/Users/owner/work/site"]?.cpu.sum, 0.4)
        let entities = await store.entities()
        XCTAssertEqual(entities.prefix(2).map(\.id), ["system", "other"])
        XCTAssertEqual(Set(entities.map(\.id)), expected)
        XCTAssertFalse(state.aggregates.contains { $0.name == "Wrong alias" })
        // Off-mode raw history never synthesizes the folded row.
        let raw = await store.recentHistory(entityID: HistoryEntityID.other); XCTAssertTrue(raw.isEmpty)
    }

    func testOtherRowHasUnknownCPUWhenNoFoldedGroupKnowsIt() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute()
        await store.updateSettings(.init(retention: .week), now: start)
        await store.ingest(snapshot(start, [process(1, "executable:/usr/libexec/a", cpu: nil, memory: nil), process(2, "executable:/usr/libexec/b", cpu: nil, memory: mebibyte)]))
        let snapshotState = await store.state()
        let other = try XCTUnwrap(rows(snapshotState, at: start)[HistoryEntityID.other])
        XCTAssertNil(other.cpu.average); XCTAssertEqual(other.cpuObservedSeconds, 0)
        XCTAssertEqual(other.memory.sum, Double(mebibyte)); XCTAssertTrue(other.partial)
    }

    func testPromotionLastsAnHourFromTheLastActiveSample() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let daemon = "executable:/usr/libexec/spiky", id = "app:" + daemon
        let quietPeer = process(2, "executable:/usr/libexec/peer", cpu: 0.1, memory: mebibyte)
        func spiky(_ cpu: Double, memory: UInt64 = mebibyte) -> ProcessSample { process(1, daemon, cpu: cpu, memory: memory) }
        let base = minute()
        await store.updateSettings(.init(retention: .week), now: base)
        func recorded(_ minutes: Double, _ processes: [ProcessSample]) async -> Bool {
            let time = base.addingTimeInterval(minutes * 60)
            await store.ingest(snapshot(time, processes))
            return rows(await store.state(), at: time)[id] != nil
        }
        var individually = await recorded(0, [spiky(0.9), quietPeer]); XCTAssertFalse(individually, "Below both thresholds folds.")
        individually = await recorded(1, [spiky(1.0), quietPeer]); XCTAssertTrue(individually, "1.0% of one core promotes.")
        individually = await recorded(2, [spiky(0), quietPeer]); XCTAssertTrue(individually, "Quiet samples within the hour stay individual.")
        // Exactly 60 minutes after the last active sample (minute 1): still promoted.
        individually = await recorded(3, [quietPeer]); XCTAssertFalse(individually)
        individually = await recorded(61, [spiky(0), quietPeer]); XCTAssertTrue(individually)
        // More than 60 minutes after it: demoted, so a quiet sample folds.
        individually = await recorded(62, [quietPeer]); XCTAssertFalse(individually)
        individually = await recorded(123, [spiky(0), quietPeer]); XCTAssertFalse(individually)
        individually = await recorded(124, [spiky(0, memory: 100 * mebibyte), quietPeer]); XCTAssertTrue(individually, "100 MiB promotes.")
        // Promotion is RAM-only: clearing memory demotes.
        await store.clearMemory()
        individually = await recorded(125, [spiky(0), quietPeer]); XCTAssertFalse(individually)
        individually = await recorded(126, [spiky(3), quietPeer]); XCTAssertTrue(individually)
        await store.clear()
        individually = await recorded(127, [spiky(0), quietPeer]); XCTAssertFalse(individually, "Clear History drops promotion state.")
    }

    func testQuietSightingsDoNotRenewPromotionAndRollupKeepsExactSums() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let daemon = "executable:/usr/libexec/spiky", id = "app:" + daemon
        let hour = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 3 * 86400)
        await store.updateSettings(.init(retention: .week), now: hour)
        // One spike, then 69 quiet minutes in which the daemon keeps appearing.
        for minute in 0..<70 {
            let time = hour.addingTimeInterval(Double(minute) * 60)
            await store.ingest(snapshot(time, [process(1, daemon, cpu: minute == 0 ? 2 : 0.5, memory: mebibyte),
                                               process(2, "executable:/usr/libexec/peer", cpu: 0.25, memory: mebibyte)], cadence: 60))
            let individual = rows(await store.state(), at: time)[id] != nil
            XCTAssertEqual(individual, minute <= 60, "minute \(minute): promotion ends an hour after the last active sample")
        }
        await store.updateSettings(.init(retention: .week), now: hour.addingTimeInterval(26 * 3600))
        let state = await store.state()
        func rolled(_ entity: String, _ offset: Double) throws -> HistoryAggregate {
            try XCTUnwrap(state.aggregates.first { $0.entityID == entity && $0.resolution == 3600 && $0.start == hour.addingTimeInterval(offset) })
        }
        let first = try rolled(id, 0), second = try rolled(id, 3600)
        XCTAssertEqual(first.samples, 60); XCTAssertEqual(first.cpu.count, 60); XCTAssertEqual(first.cpu.sum, 2 + 59 * 0.5, accuracy: 1e-9)
        XCTAssertEqual(first.cpuObservedSeconds, 3600); XCTAssertEqual(first.coverage, 1)
        XCTAssertEqual(second.samples, 1); XCTAssertEqual(second.cpu.sum, 0.5, accuracy: 1e-9)
        let quietFirst = try rolled(HistoryEntityID.other, 0), quietSecond = try rolled(HistoryEntityID.other, 3600)
        XCTAssertEqual(quietFirst.samples, 60); XCTAssertEqual(quietFirst.cpu.sum, 60 * 0.25, accuracy: 1e-9); XCTAssertEqual(quietFirst.coverage, 1)
        // Minute 60 folds the peer only; minutes 61-69 fold peer and daemon.
        XCTAssertEqual(quietSecond.samples, 10); XCTAssertEqual(quietSecond.cpu.count, 10)
        XCTAssertEqual(quietSecond.cpu.sum, 0.25 + 9 * 0.75, accuracy: 1e-9); XCTAssertEqual(quietSecond.cpu.maximum, 0.75)
        XCTAssertEqual(quietSecond.observedSeconds, 600); XCTAssertEqual(quietSecond.cpuObservedSeconds, 600)
    }

    func testAppExclusionAfterProcessExitPurgesUnprovenProcessRecords() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: dir, keyProvider: key)
        let start = minute(-5)
        await store.updateSettings(.init(retention: .week), now: start)
        let endpoint = Endpoint(address: "127.0.0.1", port: 5173, family: "IPv4", scope: "loopback")
        var server = process(50, "owned.server", cpu: 0.1, memory: mebibyte, project: "/owned/site"); server.endpoints = [endpoint]
        var kept = process(60, "owned.kept", cpu: 0.1, memory: mebibyte); kept.endpoints = [endpoint]
        await store.ingest(snapshot(start, [server, kept], cadence: 60))
        let longGone = "owned-folding:501:99:1:0"
        for target in [server.id, kept.id, longGone] { await store.recordAction(.init(timestamp: start.addingTimeInterval(1), operation: "stop", result: "done", targetID: target)) }
        func alert(_ entity: String) -> AlertEvent {
            AlertEvent(id: UUID(), category: .lowActivityServer, entityID: entity, title: "Low observed CPU", detail: "site on port 5173", startedAt: start, updatedAt: start.addingTimeInterval(2), recoveredAt: nil, notificationEligible: false)
        }
        await store.recordAlerts([alert(server.id + ":" + endpoint.id), alert(kept.id + ":" + endpoint.id)])
        // The server exits; only the other process is in the newest snapshot.
        await store.ingest(snapshot(start.addingTimeInterval(60), [kept], cadence: 60))
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.server"]), now: start.addingTimeInterval(61))
        func check(_ state: HistoryState) {
            XCTAssertEqual(state.actions.map(\.targetID), [kept.id], "Only a record whose owner is shown permitted in the RAM ring survives.")
            XCTAssertEqual(state.alerts.map(\.entityID), [kept.id + ":" + endpoint.id])
        }
        check(await store.state())
        await store.flush()
        let reloaded = HistoryStore(directory: dir, keyProvider: key); await reloaded.load()
        check(await reloaded.state())
    }

    func testAppExclusionPurgesRecordsOfAProcessEverSeenInTheExcludedApp() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: dir, keyProvider: key)
        let start = minute(-5)
        await store.updateSettings(.init(retention: .week), now: start)
        // The same process (same identity) first runs in a permitted launcher, then execs into the app excluded later.
        let launcher = process(70, "owned.launcher", cpu: 0.1, memory: mebibyte), execed = process(70, "owned.private", cpu: 0.1, memory: mebibyte)
        XCTAssertEqual(launcher.id, execed.id)
        await store.ingest(snapshot(start, [launcher], cadence: 60))
        await store.recordAction(.init(timestamp: start.addingTimeInterval(1), operation: "stop", result: "done", targetID: launcher.id))
        await store.ingest(snapshot(start.addingTimeInterval(60), [execed], cadence: 60))
        await store.ingest(snapshot(start.addingTimeInterval(120), [], cadence: 60))
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.private"]), now: start.addingTimeInterval(121))
        let state = await store.state()
        XCTAssertTrue(state.actions.isEmpty, "One permitted sighting does not prove ownership once the process was also seen in the excluded app.")
    }

    func testRecordsOlderThanTheRAMRingLoseTheirOwnerOnANewAppExclusion() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute(-30)
        await store.updateSettings(.init(retention: .week), now: start)
        // The process runs in the app excluded later, then execs into a permitted app; the excluded sighting leaves the ring.
        let before = process(73, "owned.private", cpu: 0.1, memory: mebibyte), after = process(73, "owned.launcher", cpu: 0.1, memory: mebibyte)
        await store.ingest(snapshot(start, [before], cadence: 60))
        await store.recordAction(.init(timestamp: start.addingTimeInterval(1), operation: "stop", result: "done", targetID: before.id))
        for step in 1...20 { await store.ingest(snapshot(start.addingTimeInterval(Double(step) * 60), [after], cadence: 60)) }
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.private"]), now: start.addingTimeInterval(1201))
        let state = await store.state()
        XCTAssertTrue(state.actions.isEmpty, "A record older than every RAM-ring snapshot has no provable owner.")
    }

    func testStopRecordIsCheckedAgainstItsPreviewedOwner() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute(-2)
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.private"]), now: start)
        // Neither target is in the newest snapshot, so only the previewed owner can identify the excluded one.
        await store.ingest(snapshot(start, [], cadence: 60))
        let hidden = "owned-folding:501:71:1:0", shown = "owned-folding:501:72:1:0"
        await store.recordAction(.init(timestamp: start.addingTimeInterval(1), operation: "stop", result: "done", targetID: hidden), applicationID: "owned.private")
        await store.recordAction(.init(timestamp: start.addingTimeInterval(2), operation: "stop", result: "done", targetID: shown), applicationID: "owned.public")
        let state = await store.state()
        XCTAssertEqual(state.actions.map(\.targetID), [shown])
    }

    func testStopRecordIsPurgedWithItsPreviewedOwnerAfterTheTargetExecs() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute(-3)
        await store.updateSettings(.init(retention: .week), now: start)
        // Both targets were previewed before they exec'd; the ring covers each record but shows only the permitted successors.
        let hidden = process(74, "owned.launcher", cpu: 0.1, memory: mebibyte), shown = process(75, "owned.launcher", cpu: 0.1, memory: mebibyte)
        await store.ingest(snapshot(start, [hidden, shown], cadence: 60))
        await store.recordAction(.init(timestamp: start.addingTimeInterval(1), operation: "stop", result: "refused", targetID: hidden.id), applicationID: "owned.private")
        await store.recordAction(.init(timestamp: start.addingTimeInterval(2), operation: "stop", result: "refused", targetID: shown.id), applicationID: "owned.public")
        await store.ingest(snapshot(start.addingTimeInterval(60), [hidden, shown], cadence: 60))
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.private"]), now: start.addingTimeInterval(61))
        let state = await store.state()
        XCTAssertEqual(state.actions.map(\.targetID), [shown.id], "A record previewed in a newly excluded app is purged.")
    }

    func testAnAlertUpdateEvaluatedBeforeAnExclusionIsRefusedAfterItsPurge() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute(-3)
        await store.updateSettings(.init(retention: .week), now: start)
        let server = process(76, "owned.launcher", cpu: 0.1, memory: mebibyte)
        await store.ingest(snapshot(start, [server], cadence: 60))
        let event = AlertEvent(id: UUID(), category: .lowActivityServer, entityID: server.id + ":127.0.0.1:3000", title: "Low observed CPU", detail: "Owned",
                               startedAt: start.addingTimeInterval(-600), updatedAt: start, recoveredAt: nil, notificationEligible: false)
        await store.recordAlerts([event])
        // The alert predates the RAM ring, so a new app exclusion cannot prove its owner and purges it.
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.private"]), now: start.addingTimeInterval(1))
        let purged = await store.metadata().alerts; XCTAssertTrue(purged.isEmpty)
        // A recovery the engine evaluated before the change, recorded after it, must not bring the old event back.
        var late = event; late.updatedAt = start.addingTimeInterval(2); late.recoveredAt = start.addingTimeInterval(2)
        await store.recordAlerts([late])
        let after = await store.metadata().alerts; XCTAssertTrue(after.isEmpty)
    }

    func testAFirstAlertWithEvidenceFromBeforeAnAppExclusionMustProveItsOwner() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let start = minute(-3)
        await store.updateSettings(.init(retention: .week), now: start)
        let server = process(77, "owned.launcher", cpu: 0.1, memory: mebibyte)
        await store.ingest(snapshot(start, [server], cadence: 60))
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.private"]), now: start.addingTimeInterval(1))
        func alert(startedAt: Date) -> AlertEvent {
            AlertEvent(id: UUID(), category: .lowActivityServer, entityID: server.id + ":127.0.0.1:3000", title: "Low observed CPU", detail: "Owned",
                       startedAt: startedAt, updatedAt: start.addingTimeInterval(2), recoveredAt: nil, notificationEligible: false)
        }
        // Evaluated before the exclusion and recorded after it: its evidence predates the RAM ring, so no owner is proven.
        let early = alert(startedAt: start.addingTimeInterval(-1800)), later = alert(startedAt: start.addingTimeInterval(2))
        await store.recordAlerts([early, later])
        let kept = await store.metadata().alerts.map(\.id)
        XCTAssertEqual(kept, [later.id], "Evidence gathered after the exclusion needs no further proof.")
    }

    func testLoadDropsLegacySimulatorAlertsUnderAnAlreadyMigratedRuntimeExclusion() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = minute(-3)
        await store.updateSettings(.init(retention: .week), now: start)
        let runtime = "/Library/Developer/CoreSimulator/Volumes/iOS/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime"
        func alert(_ entity: String) -> AlertEvent {
            AlertEvent(id: UUID(), category: .appCPU, entityID: entity, title: "Sustained CPU", detail: "Owned", startedAt: start, updatedAt: start.addingTimeInterval(1), recoveredAt: nil, notificationEligible: true)
        }
        let legacy = alert("bundle:\(runtime)/Contents/Resources/RuntimeRoot/Applications/Sibling.app"), unrelated = alert("bundle:/Applications/Owned Editor.app")
        await store.recordAlerts([legacy, unrelated]); await store.flush()
        // A manifest written before the load filter: the runtime exclusion is already migrated, the sibling's alert survived.
        let url = dir.appendingPathComponent("history.aesgcm")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: HistoryEnvelope.open(Data(contentsOf: url), using: key)) as? [String: Any])
        var settings = try XCTUnwrap(object["settings"] as? [String: Any]); settings["excludedApplications"] = ["simruntime:iOS 27.2.simruntime"]; object["settings"] = settings
        XCTAssertEqual((object["alerts"] as? [Any])?.count, 2)
        try HistoryEnvelope.seal(JSONSerialization.data(withJSONObject: object), using: key).write(to: url)
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let metadata = await reloaded.metadata()
        XCTAssertNil(metadata.error)
        XCTAssertEqual(metadata.alerts.map(\.id), [unrelated.id], "Legacy app-keyed alerts inside an excluded runtime are dropped on load.")
    }

    func testRuntimeExclusionPurgesRowsRecordedUnderLegacySimulatorAppIDs() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: dir, keyProvider: key)
        let start = minute(-3)
        await store.updateSettings(.init(retention: .week), now: start)
        let runtime = "/Library/Developer/CoreSimulator/Volumes/iOS/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime"
        let legacy = ["bundle:\(runtime)/Contents/Resources/RuntimeRoot/Applications/Owned.app", "bundle:\(runtime)/Contents/Resources/RuntimeRoot/Applications/Sibling.app"]
        let unrelated = "bundle:/Applications/Owned Editor.app"
        await store.ingest(snapshot(start.addingTimeInterval(1), [process(80, legacy[0], cpu: 2, memory: mebibyte), process(81, legacy[1], cpu: 2, memory: mebibyte), process(82, unrelated, cpu: 2, memory: mebibyte)], cadence: 60))
        await store.flush()
        let before = Set(await store.state().aggregates.map(\.entityID))
        XCTAssertTrue(before.isSuperset(of: (legacy + [unrelated]).map { "app:" + $0 }))
        // Settings migration widens a legacy per-app exclusion to the runtime; stored legacy rows follow it.
        let migrated = ExclusionMigration.applications([legacy[0]])
        XCTAssertEqual(migrated, ["simruntime:iOS 27.2.simruntime"])
        await store.updateSettings(.init(retention: .week, excludedApplications: migrated), now: start.addingTimeInterval(90))
        func check(_ state: HistoryState) {
            let ids = Set(state.aggregates.map(\.entityID))
            XCTAssertTrue(ids.isDisjoint(with: legacy.map { "app:" + $0 }), "Legacy rows inside an excluded runtime are purged.")
            XCTAssertTrue(ids.contains("app:" + unrelated))
        }
        check(await store.state())
        await store.flush()
        let reloaded = HistoryStore(directory: dir, keyProvider: key); await reloaded.load()
        check(await reloaded.state())
    }

    func testAnyExclusionChangePurgesOtherRowsAndExcludedPromotions() async throws {
        for projects in [false, true] {
            let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
            let key = EphemeralHistoryKeyProvider()
            let store = HistoryStore(directory: dir, keyProvider: key)
            let base = minute(-3)
            await store.updateSettings(.init(retention: .week), now: base)
            let busy = "executable:/usr/libexec/busyd"
            for offset in 0..<2 {
                await store.ingest(snapshot(base.addingTimeInterval(Double(offset) * 60), [
                    process(1, busy, cpu: 5, memory: mebibyte),
                    process(2, "executable:/usr/libexec/quietd", cpu: 0.2, memory: mebibyte, project: "/owned/excluded-project")]))
            }
            await store.flush()
            var state = await store.state()
            XCTAssertEqual(state.aggregates.filter { $0.entityID == HistoryEntityID.other }.count, 2)
            let settings = projects ? HistorySettings(retention: .week, excludedProjects: ["/owned/excluded-project"])
                                    : HistorySettings(retention: .week, excludedApplications: [busy])
            await store.updateSettings(settings, now: base.addingTimeInterval(121))
            state = await store.state(); XCTAssertNil(state.error)
            XCTAssertFalse(state.aggregates.contains { $0.entityID == HistoryEntityID.other }, "Historical sums cannot subtract an excluded contribution.")
            let reloaded = HistoryStore(directory: dir, keyProvider: key); await reloaded.load()
            let persisted = await reloaded.state(); XCTAssertNil(persisted.error)
            XCTAssertFalse(persisted.aggregates.contains { $0.entityID == HistoryEntityID.other })
            if !projects {
                // The excluded group is removed before grouping, so new sums never contain it.
                let next = base.addingTimeInterval(180)
                // A one-minute expected cadence keeps these minute-apart samples continuous, so metrics are recorded.
                await store.ingest(snapshot(next, [process(1, busy, cpu: 0.5, memory: mebibyte), process(2, "executable:/usr/libexec/quietd", cpu: 0.2, memory: mebibyte)], cadence: 60))
                let nextState = await store.state()
                let other = try XCTUnwrap(rows(nextState, at: next)[HistoryEntityID.other])
                XCTAssertEqual(other.cpu.sum, 0.2, accuracy: 1e-9)
                // Excluded promotion state is cleared: a quiet return after un-excluding folds.
                await store.updateSettings(.init(retention: .week), now: next.addingTimeInterval(1))
                let later = next.addingTimeInterval(60)
                await store.ingest(snapshot(later, [process(1, busy, cpu: 0.5, memory: mebibyte)], cadence: 60))
                let latest = rows(await store.state(), at: later)
                XCTAssertNil(latest["app:" + busy]); XCTAssertEqual(try XCTUnwrap(latest[HistoryEntityID.other]?.cpu.sum), 0.5, accuracy: 1e-9)
            }
        }
    }

    func testCadencesKeepOnlyMeasuredMinimumAndMaximum() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let hour = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600)
        await store.updateSettings(.init(retention: .week), now: hour)
        var time = hour
        for cadence in [5.0, 2, 9, 4, 3] { time.addTimeInterval(cadence); await store.ingest(snapshot(time, [], cadence: cadence)) }
        var state = await store.state()
        XCTAssertEqual(state.aggregates.first { $0.entityID == "system" }?.cadences, [2, 9])
        XCTAssertEqual(HistoryAggregate.cadenceBounds([0, 5, 10, 15]), [5, 15], "Bounds follow the values the UI can show.")
        XCTAssertEqual(HistoryAggregate.cadenceBounds([0, -1, -2]), [-2, 0])
        // Minutes merged into an hour keep only the merged extremes.
        await store.ingest(snapshot(hour.addingTimeInterval(65), [], cadence: 60))
        await store.updateSettings(.init(retention: .week), now: hour.addingTimeInterval(25 * 3600))
        state = await store.state()
        let rolled = try XCTUnwrap(state.aggregates.first { $0.entityID == "system" })
        XCTAssertEqual(rolled.resolution, 3600); XCTAssertEqual(rolled.cadences, [2, 60])
    }

    func testLegacyRowsWithManyCadencesAreReducedWhenRestaged() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let start = minute(-10)
        var kept = HistoryAggregate(entityID: "app:kept", name: "Kept", start: start, resolution: 60)
        kept.samples = 5; kept.cadences = [1, 2, 3, 4, 5]
        var excluded = HistoryAggregate(entityID: "app:excluded", name: "Excluded", start: start, resolution: 60)
        excluded.samples = 1; excluded.cadences = [5]
        try HistoryFormatFixtures.writeVersionThree(dir, key: key, groups: [[kept, excluded]], settings: .init(retention: .week, excludedApplications: ["excluded"]))
        let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
        let state = await store.state(); XCTAssertNil(state.error)
        XCTAssertEqual(state.aggregates.map(\.entityID), ["app:kept"])
        XCTAssertEqual(state.aggregates.first?.cadences, [1, 5])
    }

    func testEntityDirectoryRebuildsOnlyWhenMembershipChanges() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let base = minute(1)
        await store.updateSettings(.init(retention: .day), now: base)
        let a = process(1, "bundle:/Applications/A.app", cpu: 0, memory: mebibyte)
        let b = process(2, "bundle:/Applications/B.app", cpu: 0, memory: mebibyte)
        let c = process(3, "bundle:/Applications/C.app", cpu: 0, memory: mebibyte)
        await store.ingest(snapshot(base.addingTimeInterval(1), [a, b]))
        let first = await store.entities()
        XCTAssertEqual(first.map(\.id), ["system", "app:bundle:/Applications/A.app", "app:bundle:/Applications/B.app"])
        var builds = await store.entityDirectoryDiagnostics().builds
        let reads = await store.pagingDiagnostics().bucketReads
        var revision = await store.metadata().revision
        // Same members across samples and a minute boundary (which commits a generation): no rebuild.
        for offset in [6.0, 11, 61, 66, 121] {
            await store.ingest(snapshot(base.addingTimeInterval(offset), [a, b]))
            let next = await store.metadata().revision; XCTAssertGreaterThan(next, revision); revision = next
            let listed = await store.entities(); XCTAssertEqual(listed, first)
        }
        var diagnostics = await store.entityDirectoryDiagnostics(); XCTAssertEqual(diagnostics.builds, builds)
        var after = await store.pagingDiagnostics(); XCTAssertEqual(after.bucketReads, reads, "Listing entities never decrypts a bucket.")
        // A new entity is a membership change.
        await store.ingest(snapshot(base.addingTimeInterval(126), [a, b, c]))
        var listed = await store.entities(); XCTAssertTrue(listed.contains { $0.id == "app:bundle:/Applications/C.app" })
        diagnostics = await store.entityDirectoryDiagnostics(); XCTAssertEqual(diagnostics.builds, builds + 1); builds += 1
        // An exclusion purge is a membership change.
        await store.updateSettings(.init(retention: .day, excludedApplications: ["bundle:/Applications/A.app"]), now: base.addingTimeInterval(127))
        listed = await store.entities(); XCTAssertFalse(listed.contains { $0.id == "app:bundle:/Applications/A.app" })
        diagnostics = await store.entityDirectoryDiagnostics(); XCTAssertGreaterThan(diagnostics.builds, builds); builds = diagnostics.builds
        // Full expiry removes entities that no longer have any row.
        await store.ingest(snapshot(base.addingTimeInterval(2 * 86400), []))
        listed = await store.entities(); XCTAssertEqual(listed.map(\.id), ["system"])
        diagnostics = await store.entityDirectoryDiagnostics(); XCTAssertGreaterThan(diagnostics.builds, builds); XCTAssertEqual(diagnostics.memberTokens, 1)
        after = await store.pagingDiagnostics(); XCTAssertEqual(after.entityDirectoryCount, 1)
        await store.clear()
        listed = await store.entities(); XCTAssertTrue(listed.isEmpty)
    }

    func testRenamedEntityRefreshesDirectoryNameWithoutMembershipChange() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, keyProvider: EphemeralHistoryKeyProvider())
        let base = minute(1)
        await store.updateSettings(.init(retention: .week), now: base)
        var app = process(1, "bundle:/Applications/A.app", cpu: 0, memory: mebibyte)
        await store.ingest(snapshot(base, [app]))
        _ = await store.entities()
        app.applicationName = "Renamed"
        await store.ingest(snapshot(base.addingTimeInterval(60), [app]))
        let listed = await store.entities()
        XCTAssertEqual(listed.first { $0.id == "app:bundle:/Applications/A.app" }?.name, "Renamed")
    }
}

/// Writes stores exactly as the version 3 code did: uncompressed JSON sealed in an `AMID` envelope.
enum HistoryFormatFixtures {
    struct VersionThreeManifest: Codable {
        var version = 3
        var settings: HistorySettings
        var aggregates: [HistoryAggregate] = []
        var alerts: [AlertEvent] = []
        var actions: [ActionRecord] = []
        var shortenedByCap = false
        var segmentFiles: [String]?
    }
    static func legacySeal(_ clear: Data, key: SymmetricKey) throws -> Data {
        Data("AMID".utf8) + (try AES.GCM.seal(clear, using: key, authenticating: Data("AMID".utf8)).combined!)
    }
    @discardableResult
    static func writeVersionThree(_ directory: URL, key: SymmetricKey, groups: [[HistoryAggregate]], settings: HistorySettings = .init(retention: .week)) throws -> [String] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var files: [String] = []
        for group in groups {
            let first = group[0]
            let name = "bucket-\(Int64(first.start.timeIntervalSince1970))-\(Int(first.resolution))-\(UUID().uuidString).aesgcm"
            try legacySeal(JSONEncoder().encode(group), key: key).write(to: directory.appendingPathComponent(name)); files.append(name)
        }
        try legacySeal(JSONEncoder().encode(VersionThreeManifest(settings: settings, segmentFiles: files)), key: key).write(to: directory.appendingPathComponent("history.aesgcm"))
        return files
    }
}

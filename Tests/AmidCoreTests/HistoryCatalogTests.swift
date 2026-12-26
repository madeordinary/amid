import XCTest
import CryptoKit
@testable import AmidCore

/// The digest-bound launch catalog (`catalog.aesgcm`), its write schedule and crash behaviour, cap eviction and
/// exclusion restaging.
final class HistoryCatalogTests: XCTestCase, @unchecked Sendable {
    private struct Catalog: Decodable { var version: Int; var entities: [Entity]; var buckets: [Bucket] }
    private struct Entity: Decodable { var token: Int; var id: String; var name: String }
    private struct Bucket: Decodable { var path: String; var bytes: Int; var sha256: Data; var count: Int; var members: String }
    private struct Manifest: Decodable { var version: Int; var segmentFiles: [String]? }
    private final class Interruption: @unchecked Sendable {
        private let lock = NSLock(); private var armed = false
        let stage: HistoryCommitStage
        init(_ stage: HistoryCommitStage) { self.stage = stage }
        func arm() { lock.withLock { armed = true } }
        func disarm() { lock.withLock { armed = false } }
        func observe(_ value: HistoryCommitStage) throws { if lock.withLock({ armed }) && value == stage { throw CocoaError(.fileWriteUnknown) } }
    }
    private func location() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-catalog-" + UUID().uuidString) }
    private func catalog(_ dir: URL, key: SymmetricKey) throws -> Catalog {
        try JSONDecoder().decode(Catalog.self, from: HistoryEnvelope.open(Data(contentsOf: dir.appendingPathComponent("catalog.aesgcm")), using: key))
    }
    private func manifest(_ dir: URL, key: SymmetricKey) throws -> Manifest {
        try JSONDecoder().decode(Manifest.self, from: HistoryEnvelope.open(Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), using: key))
    }
    private func rewriteCatalog(_ dir: URL, key: SymmetricKey, _ change: (inout [String: Any]) -> Void) throws {
        let url = dir.appendingPathComponent("catalog.aesgcm")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: HistoryEnvelope.open(Data(contentsOf: url), using: key)) as? [String: Any])
        change(&object)
        try HistoryEnvelope.seal(JSONSerialization.data(withJSONObject: object), using: key).write(to: url)
    }
    private func encoded(_ state: HistoryState) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Dictionary(uniqueKeysWithValues: state.aggregates.map { ($0.id, $0) }))
    }
    private func process(_ pid: Int32, _ applicationID: String, project: String? = nil) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "owned-catalog", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/owned/\(pid)",
                      name: "owned-\(pid)", cpuPercent: 2, memoryBytes: 4096, memoryMethod: .footprint, projectPath: project,
                      applicationID: applicationID, applicationName: "Owned \(applicationID)", groupingReason: "fixture")
    }
    private func snapshot(_ time: Date, _ processes: [ProcessSample]) -> Snapshot {
        Snapshot(timestamp: time, processes: processes, cadence: 60, expectedCadence: 60, availability: .available)
    }
    private func minute(_ offset: Double) -> Date { Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 + offset * 60) }
    /// Three minutes with apps a and b and their projects, flushed so the catalog is current.
    private func activeStore(_ dir: URL, provider: EphemeralHistoryKeyProvider) async -> HistoryStore {
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = minute(-3)
        await store.updateSettings(.init(retention: .week), now: start)
        for offset in 0..<3 {
            await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 1), [process(10, "owned.a", project: "/owned/project-a"), process(11, "owned.b", project: "/owned/project-b")]))
        }
        await store.flush()
        return store
    }

    func testCataloguedLoadMatchesStateWithoutDecoding() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = await activeStore(dir, provider: provider)
        let expected = await store.state(); let names = await store.entities()
        let files = try XCTUnwrap(manifest(dir, key: key).segmentFiles), described = try catalog(dir, key: key)
        XCTAssertEqual(described.buckets.map(\.path), files, "Every committed generation is catalogued.")
        for bucket in described.buckets {
            let data = try Data(contentsOf: dir.appendingPathComponent(bucket.path))
            XCTAssertEqual(bucket.bytes, data.count); XCTAssertEqual(bucket.sha256, Data(SHA256.hash(data: data)))
        }
        XCTAssertEqual(described.buckets.map(\.count).reduce(0, +), expected.aggregates.count)
        XCTAssertEqual(Set(described.entities.map(\.id)), Set(names.map(\.id)))
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let reads = await reloaded.pagingDiagnostics().bucketReads, decodes = await reloaded.launchDecodeCount()
        XCTAssertEqual(reads, 0); XCTAssertEqual(decodes, 0, "Digest-matched generations are not decoded at launch.")
        let metadata = await reloaded.metadata(); XCTAssertNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, expected.aggregates.count)
        let reloadedNames = await reloaded.entities(); XCTAssertEqual(reloadedNames, names)
        let state = await reloaded.state(); XCTAssertEqual(try encoded(state), try encoded(expected))
        let query = await reloaded.history(entityID: "app:owned.a", since: Date().addingTimeInterval(-3600), until: Date())
        XCTAssertNil(query.error); XCTAssertEqual(query.points.count, 3)
        // A flipped tag no longer matches its digest, so the generation is decoded, fails authentication and fails launch.
        let manifestBytes = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        let target = dir.appendingPathComponent(try XCTUnwrap(files.last))
        var data = try Data(contentsOf: target); data[data.count - 1] ^= 1; try data.write(to: target)
        let tampered = HistoryStore(directory: dir, keyProvider: provider); await tampered.load()
        let failed = await tampered.metadata(); XCTAssertNotNil(failed.error)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), manifestBytes)
    }

    func testDigestIsVerifiedOnLaterReadsToo() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        _ = await activeStore(dir, provider: provider)
        let files = try XCTUnwrap(manifest(dir, key: key).segmentFiles)
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        // Replace a committed generation after launch with another valid generation from the same store.
        try Data(contentsOf: dir.appendingPathComponent(files[0])).write(to: dir.appendingPathComponent(files[1]))
        let query = await reloaded.history(entityID: "app:owned.a", since: Date().addingTimeInterval(-3600), until: Date())
        XCTAssertNotNil(query.error); XCTAssertTrue(query.points.isEmpty)
    }

    func testUncataloguedVersionThreeStoreIsDecodedOnceThenCatalogued() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let start = minute(0)
        func row(_ entity: String, _ time: Date) -> HistoryAggregate {
            var value = HistoryAggregate(entityID: entity, name: "Owned " + entity, start: time, resolution: 60)
            value.samples = 12; value.observedSeconds = 60; value.cpu.add(3); value.cadences = [5]
            return value
        }
        let files = try HistoryFormatFixtures.writeVersionThree(dir, key: key, groups: [[row("system", start.addingTimeInterval(-300)), row("app:legacy", start.addingTimeInterval(-300))], [row("system", start.addingTimeInterval(-240))]])
        let first = HistoryStore(directory: dir, keyProvider: provider); await first.load()
        let firstDecodes = await first.launchDecodeCount(); XCTAssertEqual(firstDecodes, files.count, "Without a catalog every generation is decoded.")
        let expected = await first.state(); XCTAssertNil(expected.error); XCTAssertEqual(expected.aggregates.count, 3)
        XCTAssertEqual(try manifest(dir, key: key).version, 4)
        XCTAssertEqual(try catalog(dir, key: key).buckets.map(\.path).sorted(), files.sorted(), "The upgrade load writes a catalog.")
        let second = HistoryStore(directory: dir, keyProvider: provider); await second.load()
        let reads = await second.pagingDiagnostics().bucketReads, decodes = await second.launchDecodeCount()
        XCTAssertEqual(reads, 0); XCTAssertEqual(decodes, 0)
        let state = await second.state(); XCTAssertNil(state.error); XCTAssertEqual(try encoded(state), try encoded(expected))
        let names = await second.entities(); XCTAssertEqual(names.map(\.name), ["Owned system", "Owned app:legacy"])
    }

    func testMalformedCatalogsFailClosedWithoutTrappingOrReplacingFiles() async throws {
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("unknown member", { object in var buckets = object["buckets"] as! [[String: Any]]; buckets[0]["members"] = "999999"; object["buckets"] = buckets }),
            ("duplicate member", { object in
                var buckets = object["buckets"] as! [[String: Any]]
                let token = String((buckets[0]["members"] as! String).split(separator: ",")[0])
                buckets[0]["members"] = token + "," + token; object["buckets"] = buckets }),
            ("empty member", { object in var buckets = object["buckets"] as! [[String: Any]]; buckets[0]["members"] = (buckets[0]["members"] as! String) + ","; object["buckets"] = buckets }),
            ("time out of range", { object in var buckets = object["buckets"] as! [[String: Any]]; buckets[0]["first"] = -1e300; object["buckets"] = buckets }),
            ("resolution out of range", { object in var buckets = object["buckets"] as! [[String: Any]]; buckets[0]["resolution"] = 1e300; object["buckets"] = buckets }),
            ("missing table", { object in object.removeValue(forKey: "buckets") }),
            ("logical mismatch", { object in
                var buckets = object["buckets"] as! [[String: Any]]
                for field in ["first", "last", "end"] { buckets[0][field] = (buckets[0][field] as! Double) + 86400 }
                object["buckets"] = buckets }),
            // Minute generations are uniform: one start and resolution per row, one row per member.
            ("uniform with a short end", { object in
                var buckets = object["buckets"] as! [[String: Any]]; precondition(buckets[0]["uniform"] as! Bool)
                buckets[0]["end"] = (buckets[0]["first"] as! Double) + 1; object["buckets"] = buckets }),
            ("uniform with more rows than members", { object in
                var buckets = object["buckets"] as! [[String: Any]]; precondition(buckets[0]["uniform"] as! Bool)
                buckets[0]["count"] = (buckets[0]["count"] as! Int) + 1; object["buckets"] = buckets }),
            ("uniform spanning two starts", { object in
                var buckets = object["buckets"] as! [[String: Any]]; precondition(buckets[0]["uniform"] as! Bool)
                buckets[0]["last"] = (buckets[0]["first"] as! Double) + 30; object["buckets"] = buckets }),
        ]
        for (label, change) in cases {
            let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
            let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
            _ = await activeStore(dir, provider: provider)
            try rewriteCatalog(dir, key: key, change)
            let before = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
            let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
            let metadata = await store.metadata(); XCTAssertNotNil(metadata.error, label)
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), before, label)
        }
    }

    func testIncludeKeepsProjectRowsRecordedWhileTheAppWasExcluded() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = minute(-4)
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.a"]), now: start)
        for offset in 0..<3 {
            await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 1), [process(10, "owned.a", project: "/owned/project-a"), process(11, "owned.b", project: "/owned/project-b")]))
        }
        await store.flush()
        func projectRows(_ state: HistoryState) -> Int { state.aggregates.filter { $0.entityID.hasPrefix("project:") }.count }
        let before = projectRows(await store.state())
        XCTAssertEqual(before, 3)
        await store.updateSettings(.init(retention: .week), now: start.addingTimeInterval(200))
        let after = projectRows(await store.state())
        XCTAssertEqual(after, before, "Removing an app exclusion keeps project rows recorded without that app.")
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let reloadedRows = projectRows(await reloaded.state())
        XCTAssertEqual(reloadedRows, before)
    }

    func testClearInterruptedOnEitherSideOfTheManifestAndRetriedKeepsSettingsAndAConsistentStore() async throws {
        for stage in [HistoryCommitStage.generationsDurable, .manifestDurable] {
            let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
            let provider = EphemeralHistoryKeyProvider(), interruption = Interruption(stage)
            let store = HistoryStore(directory: dir, keyProvider: provider, commitObserver: { try interruption.observe($0) })
            let start = minute(-3)
            await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.x"]), now: start)
            for offset in 0..<2 { await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 1), [process(10, "owned.a", project: "/owned/project-a")])) }
            await store.flush()
            let rows = await store.metadata().aggregateCount
            XCTAssertGreaterThan(rows, 0)
            interruption.arm(); await store.clear()
            // Retrying on the same actor (whose failed commit set `failure`) still commits before deleting anything.
            await store.clear()
            let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
            let metadata = await reloaded.metadata()
            XCTAssertNil(metadata.error, "\(stage)")
            XCTAssertEqual(metadata.settings.excludedApplications, ["owned.x"], "Clear never loses saved preferences (\(stage)).")
            XCTAssertEqual(metadata.settings.retention, .week)
            if stage == .generationsDurable {
                XCTAssertEqual(metadata.aggregateCount, rows, "Interrupted before its manifest, Clear leaves the old store intact.")
            } else {
                XCTAssertEqual(metadata.aggregateCount, 0, "Interrupted after its manifest, Clear has committed.")
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("bucket-") }
                XCTAssertTrue(leftovers.isEmpty, "The next load's directory scan deletes the old generations.")
            }
            // Once writes succeed again, the same actor finishes the Clear.
            interruption.disarm(); await store.clear()
            let cleared = HistoryStore(directory: dir, keyProvider: provider); await cleared.load()
            let final = await cleared.metadata()
            XCTAssertNil(final.error, "\(stage)"); XCTAssertEqual(final.aggregateCount, 0, "\(stage)")
            XCTAssertEqual(final.settings.excludedApplications, ["owned.x"]); XCTAssertEqual(final.settings.retention, .week)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("bucket-") }
            XCTAssertTrue(remaining.isEmpty, "\(stage)")
        }
    }

    func testACatalogThatDoesNotAuthenticateIsTreatedAsMissing() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = await activeStore(dir, provider: provider)
        let expected = await store.state()
        let files = try XCTUnwrap(manifest(dir, key: key).segmentFiles)
        let url = dir.appendingPathComponent("catalog.aesgcm")
        var bytes = try Data(contentsOf: url); bytes[bytes.count - 1] ^= 1; try bytes.write(to: url)
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let metadata = await reloaded.metadata(); XCTAssertNil(metadata.error, "The catalog is only a launch cache.")
        let decodes = await reloaded.launchDecodeCount(); XCTAssertEqual(decodes, files.count, "Every generation is decoded and verified on its own.")
        let state = await reloaded.state(); XCTAssertEqual(try encoded(state), try encoded(expected))
        XCTAssertEqual(try catalog(dir, key: key).buckets.map(\.path).sorted(), files.sorted(), "The load writes a fresh catalog.")
    }

    func testAnAuthenticatedCatalogThatDoesNotDecompressFailsClosed() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        _ = await activeStore(dir, provider: provider)
        // Written with the store's own key, so it authenticates; its payload is not an LZFSE stream.
        let magic = Data("AMZ1".utf8)
        let frame = magic + (try XCTUnwrap(AES.GCM.seal(Data(repeating: 7, count: 64), using: key, authenticating: magic).combined))
        try frame.write(to: dir.appendingPathComponent("catalog.aesgcm"))
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let metadata = await reloaded.metadata(); XCTAssertNotNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, 0)
    }

    func testAManifestThatCannotBeLookedUpAtLaunchIsUnavailableAndClearKeepsItsPreferences() async throws {
        let dir = location(); defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path); try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider()
        let store = await activeStore(dir, provider: provider)
        let preferences = HistorySettings(retention: .month, aliases: ["app:owned.a": "Owned alias"], excludedApplications: ["owned.x"])
        await store.updateSettings(preferences); await store.flush()
        // Without search permission the manifest looks absent at launch; access returns before Clear.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        let fresh = HistoryStore(directory: dir, keyProvider: provider); await fresh.load()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let hidden = await fresh.metadata()
        XCTAssertNotNil(hidden.error, "An unreadable manifest is not a new store."); XCTAssertNil(hidden.settings.retention)
        let recovered = await fresh.clear()
        XCTAssertEqual(recovered, HistoryClearResult(recovered: preferences))
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let metadata = await reloaded.metadata()
        XCTAssertNil(metadata.error); XCTAssertEqual(metadata.settings, preferences); XCTAssertEqual(metadata.aggregateCount, 0)
    }

    func testAGenerationThatFailsToLoadStillShowsSavedPreferencesAndClearKeepsThem() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = await activeStore(dir, provider: provider)
        let preferences = HistorySettings(retention: .month, aliases: ["app:owned.a": "Owned alias"], excludedApplications: ["owned.x"], excludedProjects: ["/owned/hidden"])
        await store.updateSettings(preferences); await store.flush()
        let files = try XCTUnwrap(manifest(dir, key: key).segmentFiles)
        try FileManager.default.removeItem(at: dir.appendingPathComponent(files[0]))
        // A fresh launch: the manifest authenticates, but a listed generation is missing, so the store is unavailable.
        let fresh = HistoryStore(directory: dir, keyProvider: provider); await fresh.load()
        let failed = await fresh.metadata()
        XCTAssertNotNil(failed.error); XCTAssertEqual(failed.aggregateCount, 0)
        XCTAssertEqual(failed.settings, preferences, "Saved preferences are shown even though the rows cannot be loaded.")
        await fresh.clear()
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let metadata = await reloaded.metadata()
        XCTAssertNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, 0)
        XCTAssertEqual(metadata.settings, preferences, "Clear re-commits the saved preferences instead of deleting them.")
    }

    func testSubstitutedGenerationFailsClosedWithoutSurfacingRows() async throws {
        for keepCatalog in [true, false] {
            let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
            let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
            _ = await activeStore(dir, provider: provider)
            let files = try XCTUnwrap(manifest(dir, key: key).segmentFiles)
            try Data(contentsOf: dir.appendingPathComponent(files[0])).write(to: dir.appendingPathComponent(files[1]))
            if !keepCatalog { try FileManager.default.removeItem(at: dir.appendingPathComponent("catalog.aesgcm")) }
            let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
            let metadata = await store.metadata(); XCTAssertNotNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, 0)
            let state = await store.state(); XCTAssertTrue(state.aggregates.isEmpty)
            let names = await store.entities(); XCTAssertTrue(names.isEmpty)
        }
    }

    func testPreExclusionGenerationSwapCannotResurrectExcludedEntity() async throws {
        for staleCatalog in [false, true] {
            let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
            let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
            let store = await activeStore(dir, provider: provider)
            let before = try XCTUnwrap(manifest(dir, key: key).segmentFiles)
            let oldBytes = try Dictionary(uniqueKeysWithValues: before.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0))) })
            let oldCatalog = try Data(contentsOf: dir.appendingPathComponent("catalog.aesgcm"))
            await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.a"]), now: minute(0))
            let after = try XCTUnwrap(manifest(dir, key: key).segmentFiles)
            XCTAssertFalse(try catalog(dir, key: key).entities.contains { $0.id == "app:owned.a" }, "The exclusion commit rewrites the catalog.")
            // Put each pre-exclusion generation's bytes back under its replacement's path.
            for (old, new) in zip(before.sorted(), after.sorted()) { try oldBytes[old]!.write(to: dir.appendingPathComponent(new)) }
            if staleCatalog { try oldCatalog.write(to: dir.appendingPathComponent("catalog.aesgcm")) }
            let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
            let state = await reloaded.state()
            if !staleCatalog {
                // The current catalog recorded the replacement bytes: the swap is detected and nothing surfaces.
                XCTAssertNotNil(state.error); XCTAssertTrue(state.aggregates.isEmpty)
                let names = await reloaded.entities(); XCTAssertTrue(names.isEmpty)
                continue
            }
            // With the older catalog restored too, the swapped generations are decoded, and the exclusion still filters them.
            XCTAssertNil(state.error)
            XCTAssertFalse(state.aggregates.contains { $0.entityID == "app:owned.a" })
            let names = await reloaded.entities(); XCTAssertFalse(names.contains { $0.id == "app:owned.a" })
            XCTAssertFalse(try catalog(dir, key: key).entities.contains { $0.id == "app:owned.a" })
            // Rollup decodes those generations again a day later; the exclusion still holds.
            await reloaded.updateSettings(.init(retention: .week, excludedApplications: ["owned.a"]), now: minute(26 * 60))
            let rolled = await reloaded.state(); XCTAssertNil(rolled.error)
            XCTAssertTrue(rolled.aggregates.contains { $0.resolution == 3600 })
            XCTAssertFalse(rolled.aggregates.contains { $0.entityID == "app:owned.a" })
        }
    }

    func testCatalogIsWrittenHourlyAndOnLifecycleChangesOnly() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = minute(-120)
        await store.updateSettings(.init(retention: .week), now: start)
        func catalogBytes() throws -> Data { try Data(contentsOf: dir.appendingPathComponent("catalog.aesgcm")) }
        await store.ingest(snapshot(start.addingTimeInterval(1), [process(10, "owned.a"), process(11, "owned.b")]))
        let first = try catalogBytes(); let manifestBefore = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        for offset in 1...5 { await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 1), [process(10, "owned.a"), process(11, "owned.b")])) }
        XCTAssertEqual(try catalogBytes(), first, "Minute commits leave the catalog alone.")
        XCTAssertNotEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), manifestBefore)
        await store.ingest(snapshot(start.addingTimeInterval(3601), [process(10, "owned.a"), process(11, "owned.b")]))
        let hourly = try catalogBytes(); XCTAssertNotEqual(hourly, first, "An hour of data time rewrites it.")
        XCTAssertEqual(try catalog(dir, key: key).buckets.count, try XCTUnwrap(manifest(dir, key: key).segmentFiles).count)
        await store.flush()
        let flushed = try catalogBytes(); XCTAssertNotEqual(flushed, hourly, "Flush rewrites it.")
        await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.b"]), now: start.addingTimeInterval(3602))
        XCTAssertFalse(try catalog(dir, key: key).entities.contains { $0.id == "app:owned.b" }, "An exclusion rewrites it without the excluded name.")
        await store.updateSettings(.init(retention: .off), now: start.addingTimeInterval(3603))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("catalog.aesgcm").path), "Off keeps no catalog.")
        await store.updateSettings(.init(retention: .week), now: start.addingTimeInterval(3604))
        await store.ingest(snapshot(start.addingTimeInterval(3665), [process(10, "owned.a")]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("catalog.aesgcm").path))
        await store.clear()
        XCTAssertNotNil(try? catalog(dir, key: key))
        XCTAssertTrue(try catalog(dir, key: key).entities.isEmpty, "Clear leaves only an empty catalog.")
    }

    func testCrashOnEitherSideOfTheCatalogWriteRecoversWithoutExcludedData() async throws {
        for stage in [HistoryCommitStage.manifestDurable, .catalogDurable] {
            let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
            let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
            _ = await activeStore(dir, provider: provider)
            let previous = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("bucket-") })
            let interruption = Interruption(stage)
            let store = HistoryStore(directory: dir, keyProvider: provider, commitObserver: interruption.observe)
            await store.load(); interruption.arm()
            await store.updateSettings(.init(retention: .week, excludedApplications: ["owned.a"]), now: minute(0))
            let failed = await store.metadata(); XCTAssertNotNil(failed.error)
            // Both interruptions precede garbage collection.
            for name in previous { XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)) }
            let catalogued = try catalog(dir, key: key).entities.contains { $0.id == "app:owned.a" }
            XCTAssertEqual(catalogued, stage == .manifestDurable, "Before the catalog write the previous (now stale) catalog remains.")
            let restored = HistoryStore(directory: dir, keyProvider: provider); await restored.load()
            let state = await restored.state(); XCTAssertNil(state.error)
            XCTAssertTrue(state.settings.excludedApplications.contains("owned.a"))
            XCTAssertFalse(state.aggregates.contains { $0.entityID == "app:owned.a" })
            XCTAssertTrue(state.aggregates.contains { $0.entityID == "app:owned.b" })
            XCTAssertFalse(try catalog(dir, key: key).entities.contains { $0.id == "app:owned.a" })
            let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("bucket-") })
            XCTAssertEqual(remaining, Set(try XCTUnwrap(manifest(dir, key: key).segmentFiles)), "Load garbage-collects superseded generations.")
        }
    }

    func testTightCapWithDistinctEntitiesEvictsInBatchesAndForgetsEvictedNames() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = HistoryStore(directory: dir, keyProvider: provider, maxBytes: 9_000)
        let start = minute(-40)
        await store.updateSettings(.init(retention: .week), now: start)
        for offset in 0..<30 {
            await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 1), [process(Int32(100 + offset), "bundle:/Applications/Owned Distinct \(offset).app")]))
        }
        await store.flush()
        let metadata = await store.metadata()
        XCTAssertNil(metadata.error); XCTAssertTrue(metadata.shortenedByCap); XCTAssertLessThanOrEqual(metadata.storageBytes, 9_000)
        let state = await store.state(); let surviving = Set(state.aggregates.map(\.entityID))
        XCTAssertFalse(surviving.contains("app:bundle:/Applications/Owned Distinct 0.app"))
        XCTAssertTrue(surviving.contains("app:bundle:/Applications/Owned Distinct 29.app"))
        let described = try catalog(dir, key: key)
        XCTAssertEqual(Set(described.entities.map(\.id)), surviving, "The catalog names only entities with surviving rows.")
        let reloaded = HistoryStore(directory: dir, keyProvider: provider, maxBytes: 9_000); await reloaded.load()
        let restored = await reloaded.state(); XCTAssertNil(restored.error); XCTAssertEqual(try encoded(restored), try encoded(state))
    }

    func testMinuteCommitsDeleteSupersededGenerationsWithoutAFullScan() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = minute(-10)
        await store.updateSettings(.init(retention: .week), now: start)
        for offset in 0..<6 {
            // Two samples per minute: the working minute is restaged at each minute commit.
            await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 1), [process(10, "owned.a")]))
            await store.ingest(snapshot(start.addingTimeInterval(Double(offset) * 60 + 31), [process(10, "owned.a"), process(11, "owned.b")]))
        }
        let onDisk = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("bucket-") })
        XCTAssertEqual(onDisk, Set(try XCTUnwrap(manifest(dir, key: key).segmentFiles)))
    }

    func testRepeatedMinuteRollupsIntoOneHourKeepExactSums() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let hour = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 2 * 86400)
        await store.updateSettings(.init(retention: .week), now: hour)
        for offset in 0..<5 {
            var sample = snapshot(hour.addingTimeInterval(Double(offset) * 60 + 1), [process(10, "owned.a")])
            sample.processes[0].cpuPercent = Double(offset + 1)
            await store.ingest(sample)
        }
        await store.flush()
        // Each pass a minute later rolls one more minute into the same hourly generation.
        for offset in 0..<5 { await store.updateSettings(.init(retention: .week), now: hour.addingTimeInterval(86400 + Double(offset) * 60 + 30)) }
        let state = await store.state(); XCTAssertNil(state.error)
        let rolled = try XCTUnwrap(state.aggregates.first { $0.entityID == "app:owned.a" && $0.resolution == 3600 })
        XCTAssertFalse(state.aggregates.contains { $0.entityID == "app:owned.a" && $0.resolution == 60 })
        XCTAssertEqual(rolled.samples, 5); XCTAssertEqual(rolled.cpu.count, 5); XCTAssertEqual(rolled.cpu.sum, 15); XCTAssertEqual(rolled.cpu.maximum, 5)
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let restored = await reloaded.state(); XCTAssertEqual(try encoded(restored), try encoded(state))
    }

    func testExclusionRestagesOnlyGenerationsHoldingAnAffectedEntity() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = minute(-4)
        await store.updateSettings(.init(retention: .week), now: start)
        let a = process(10, "bundle:/Applications/A.app"), b = process(11, "bundle:/Applications/B.app"), c = process(12, "bundle:/Applications/C.app")
        await store.ingest(snapshot(start.addingTimeInterval(1), [a, b]))
        await store.ingest(snapshot(start.addingTimeInterval(61), [b]))
        await store.ingest(snapshot(start.addingTimeInterval(121), [c]))
        await store.flush()
        let before = Set(try XCTUnwrap(manifest(dir, key: key).segmentFiles))
        await store.updateSettings(.init(retention: .week, excludedApplications: ["bundle:/Applications/A.app"]), now: start.addingTimeInterval(122))
        let after = Set(try XCTUnwrap(manifest(dir, key: key).segmentFiles))
        XCTAssertEqual(before.subtracting(after).count, 1, "Only the generation that held A is rewritten.")
        XCTAssertEqual(after.subtracting(before).count, 1)
        let state = await store.state()
        XCTAssertFalse(state.aggregates.contains { $0.entityID == "app:bundle:/Applications/A.app" })
        XCTAssertEqual(state.aggregates.filter { $0.entityID == "app:bundle:/Applications/B.app" }.count, 2)
    }
}

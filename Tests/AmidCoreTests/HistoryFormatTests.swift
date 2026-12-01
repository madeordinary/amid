import XCTest
import CryptoKit
@testable import AmidCore

/// Version 4 manifests and `AMZ1` compressed envelopes, including the version 3 upgrade path.
final class HistoryFormatTests: XCTestCase, @unchecked Sendable {
    private struct Manifest: Codable {
        var version: Int
        var settings: HistorySettings
        var aggregates: [HistoryAggregate] = []
        var alerts: [AlertEvent] = []
        var actions: [ActionRecord] = []
        var shortenedByCap = false
        var segmentFiles: [String]?
        var entities: [CatalogEntity]? = nil
        var buckets: [CatalogBucket]? = nil
    }
    private struct CatalogEntity: Codable { var token: Int; var id: String; var name: String }
    private struct CatalogBucket: Codable { var path: String; var count: Int; var members: String }
    private func location() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-format-" + UUID().uuidString) }
    private func manifest(_ directory: URL, key: SymmetricKey) throws -> Manifest {
        try JSONDecoder().decode(Manifest.self, from: HistoryEnvelope.open(Data(contentsOf: directory.appendingPathComponent("history.aesgcm")), using: key))
    }
    private func row(_ entity: String, _ start: Date) -> HistoryAggregate {
        var value = HistoryAggregate(entityID: entity, name: "Owned " + entity, start: start, resolution: 60)
        value.samples = 12; value.observedSeconds = 60; value.cpuObservedSeconds = 60; value.memoryObservedSeconds = 60
        value.cpu.add(3); value.memory.add(4096); value.memoryMethods = [.footprint]; value.cadences = [5]
        return value
    }
    private func encoded(_ state: HistoryState) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Dictionary(uniqueKeysWithValues: state.aggregates.map { ($0.id, $0) }))
    }

    func testCompressedEnvelopeRoundTripsAndAuthenticatesItsMarker() throws {
        let key = SymmetricKey(size: .bits256)
        let plain = Data(String(repeating: "{\"entityID\":\"app:owned\",\"cpu\":1}", count: 400).utf8)
        let sealed = try HistoryEnvelope.seal(plain, using: key)
        XCTAssertEqual(sealed.prefix(4), Data("AMZ1".utf8))
        XCTAssertLessThan(sealed.count, plain.count / 4, "Repetitive JSON compresses before encryption.")
        XCTAssertEqual(try HistoryEnvelope.open(sealed, using: key), plain)
        XCTAssertThrowsError(try HistoryEnvelope.open(sealed, using: SymmetricKey(size: .bits256)))
        var relabeled = sealed; relabeled.replaceSubrange(0..<4, with: Data("AMID".utf8))
        XCTAssertThrowsError(try HistoryEnvelope.open(relabeled, using: key), "The marker is authenticated data.")
        var tampered = sealed; tampered[tampered.count - 1] ^= 1
        XCTAssertThrowsError(try HistoryEnvelope.open(tampered, using: key))
        XCTAssertThrowsError(try HistoryEnvelope.open(Data("AMZ2".utf8) + sealed.dropFirst(4), using: key))
        let legacy = try HistoryFormatFixtures.legacySeal(plain, key: key)
        XCTAssertEqual(try HistoryEnvelope.open(legacy, using: key), plain)
    }

    func testDecompressionBoundAndTruncatedStreamsFailClosed() throws {
        let plain = Data(count: 1024 * 1024)
        let packed = try (plain as NSData).compressed(using: .lzfse) as Data
        XCTAssertEqual(try HistoryEnvelope.inflate(packed, limit: plain.count), plain)
        XCTAssertThrowsError(try HistoryEnvelope.inflate(packed, limit: plain.count - 1))
        XCTAssertThrowsError(try HistoryEnvelope.inflate(packed.prefix(packed.count / 2), limit: plain.count))
        XCTAssertThrowsError(try HistoryEnvelope.inflate(Data(), limit: plain.count))
        XCTAssertThrowsError(try HistoryEnvelope.seal(Data(count: HistoryEnvelope.maximumPlaintextBytes + 1), using: SymmetricKey(size: .bits256)),
                             "The writer never commits a payload the reader would refuse.")
    }

    func testOversizedCompressedBucketFailsLoadClosedAndPreservesFiles() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A small authenticated frame that expands past the 64 MiB bound.
        let bomb = Data(count: HistoryEnvelope.maximumPlaintextBytes + 1)
        let packed = try (bomb as NSData).compressed(using: .lzfse) as Data
        XCTAssertLessThan(packed.count, 1024 * 1024)
        let name = "bucket-\(Int64(floor(Date().timeIntervalSince1970 / 60) * 60))-60-owned-bomb.aesgcm"
        try (Data("AMZ1".utf8) + AES.GCM.seal(packed, using: key, authenticating: Data("AMZ1".utf8)).combined!).write(to: dir.appendingPathComponent(name))
        let manifest = Manifest(version: 4, settings: .init(retention: .week), segmentFiles: [name])
        try HistoryEnvelope.seal(JSONEncoder().encode(manifest), using: key).write(to: dir.appendingPathComponent("history.aesgcm"))
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let manifestBytes = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
        let metadata = await store.metadata(); XCTAssertNotNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), manifestBytes)
    }

    func testVersionThreeStoreLoadsUpgradesToVersionFourAndKeepsRowsAcrossPersists() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let now = Date(); let minute = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
        let hour = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 3600) * 3600 - 30 * 3600)
        var hourly = row("app:legacy", hour); hourly.resolution = 3600; hourly.samples = 720
        let legacyRows = [[row("system", minute.addingTimeInterval(-300)), row("app:legacy", minute.addingTimeInterval(-300))], [hourly]]
        let files = try HistoryFormatFixtures.writeVersionThree(dir, key: key, groups: legacyRows)
        let legacyBytes = try Dictionary(uniqueKeysWithValues: files.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0))) })
        let store = HistoryStore(directory: dir, keyProvider: provider, commitObserver: { _ in }, loadReferenceDate: now)
        await store.load()
        let loaded = await store.state(); XCTAssertNil(loaded.error); XCTAssertEqual(loaded.aggregates.count, 3)
        // The manifest is rewritten as version 4; old ciphertext generations remain valid members.
        let upgraded = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        XCTAssertEqual(upgraded.prefix(4), Data("AMZ1".utf8), "A version 3 reader rejects this marker before decoding.")
        let decoded = try manifest(dir, key: key)
        XCTAssertEqual(decoded.version, 4); XCTAssertTrue(decoded.aggregates.isEmpty)
        XCTAssertEqual(Set(decoded.segmentFiles ?? []), Set(files))
        for (name, bytes) in legacyBytes { XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name)), bytes) }
        // A version 4 manifest must load its segments; a later persist must not drop them.
        let reloaded = HistoryStore(directory: dir, keyProvider: provider, commitObserver: { _ in }, loadReferenceDate: now)
        await reloaded.load()
        var state = await reloaded.state(); XCTAssertNil(state.error)
        XCTAssertEqual(try encoded(state), try encoded(loaded))
        var sample = Snapshot(timestamp: minute.addingTimeInterval(1), availability: .available); sample.system.cpuPercent = 7
        await reloaded.ingest(sample); await reloaded.flush()
        state = await reloaded.state(); XCTAssertNil(state.error); XCTAssertEqual(state.aggregates.count, 4)
        let final = HistoryStore(directory: dir, keyProvider: provider, commitObserver: { _ in }, loadReferenceDate: now)
        await final.load()
        let restored = await final.state(); XCTAssertNil(restored.error)
        XCTAssertEqual(try encoded(restored), try encoded(state))
        let newFiles = Set(try manifest(dir, key: key).segmentFiles ?? []).subtracting(files)
        XCTAssertEqual(newFiles.count, 1)
        for name in newFiles { XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name)).prefix(4), Data("AMZ1".utf8)) }
    }

    private func activeStore(_ dir: URL, provider: EphemeralHistoryKeyProvider, minutes: Int = 3) async -> (store: HistoryStore, start: Date) {
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 - Double(minutes) * 60)
        await store.updateSettings(.init(retention: .week), now: start)
        for minute in 0..<minutes {
            let processes = ["a", "b"].enumerated().map { index, app in
                ProcessSample(identity: .init(bootID: "owned-catalog", pid: Int32(10 + index), uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/owned/" + app,
                              name: app, cpuPercent: 2, memoryBytes: 4096, memoryMethod: .footprint, projectPath: "/owned/project-" + app,
                              applicationID: "owned." + app, applicationName: "Owned " + app.uppercased(), groupingReason: "fixture")
            }
            await store.ingest(Snapshot(timestamp: start.addingTimeInterval(Double(minute) * 60 + 1), processes: processes, cadence: 60, expectedCadence: 60, availability: .available))
        }
        await store.flush()
        return (store, start)
    }
    private func rewriteManifest(_ dir: URL, key: SymmetricKey, _ change: (inout [String: Any]) -> Void) throws {
        let url = dir.appendingPathComponent("history.aesgcm")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: HistoryEnvelope.open(Data(contentsOf: url), using: key)) as? [String: Any])
        change(&object)
        try HistoryEnvelope.seal(JSONSerialization.data(withJSONObject: object), using: key).write(to: url)
    }

    func testCataloguedLoadAuthenticatesWithoutDecodingAndMatchesState() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let (store, _) = await activeStore(dir, provider: provider)
        let expected = await store.state(); let names = await store.entities()
        let decoded = try manifest(dir, key: key)
        let files = try XCTUnwrap(decoded.segmentFiles); let buckets = try XCTUnwrap(decoded.buckets)
        XCTAssertEqual(buckets.map(\.path), files, "Every committed generation is catalogued.")
        XCTAssertEqual(buckets.map(\.count).reduce(0, +), expected.aggregates.count)
        XCTAssertEqual(Set(try XCTUnwrap(decoded.entities).map(\.id)), Set(names.map(\.id)))
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let reads = await reloaded.pagingDiagnostics().bucketReads
        XCTAssertEqual(reads, 0, "Launch authenticates catalogued generations without decoding them.")
        let metadata = await reloaded.metadata(); XCTAssertNil(metadata.error); XCTAssertEqual(metadata.aggregateCount, expected.aggregates.count)
        let reloadedNames = await reloaded.entities(); XCTAssertEqual(reloadedNames, names)
        let state = await reloaded.state(); XCTAssertEqual(try encoded(state), try encoded(expected))
        let query = await reloaded.history(entityID: "app:owned.a", since: Date().addingTimeInterval(-3600), until: Date())
        XCTAssertNil(query.error); XCTAssertEqual(query.points.count, 3)
        // Authentication still covers every generation: a flipped tag fails launch and leaves the manifest untouched.
        let manifestBytes = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        let target = dir.appendingPathComponent(try XCTUnwrap(files.last))
        var data = try Data(contentsOf: target); data[data.count - 1] ^= 1; try data.write(to: target)
        let tampered = HistoryStore(directory: dir, keyProvider: provider); await tampered.load()
        let failed = await tampered.metadata(); XCTAssertNotNil(failed.error)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), manifestBytes)
    }

    func testUncataloguedVersionThreeManifestIsDecodedOnceThenCatalogued() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let minute = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
        let files = try HistoryFormatFixtures.writeVersionThree(dir, key: key, groups: [[row("system", minute.addingTimeInterval(-300)), row("app:legacy", minute.addingTimeInterval(-300))], [row("system", minute.addingTimeInterval(-240))]])
        let first = HistoryStore(directory: dir, keyProvider: provider); await first.load()
        let expected = await first.state(); XCTAssertNil(expected.error); XCTAssertEqual(expected.aggregates.count, 3)
        let decoded = try manifest(dir, key: key)
        XCTAssertEqual(decoded.version, 4); XCTAssertEqual(try XCTUnwrap(decoded.buckets).map(\.path).sorted(), files.sorted())
        let second = HistoryStore(directory: dir, keyProvider: provider); await second.load()
        let state = await second.state(); XCTAssertNil(state.error); XCTAssertEqual(try encoded(state), try encoded(expected))
        let names = await second.entities(); XCTAssertEqual(names.map(\.name), ["Owned system", "Owned app:legacy"])
    }

    func testCatalogNamingAnUnknownMemberFailsClosedAndPreservesBytes() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        _ = await activeStore(dir, provider: provider)
        try rewriteManifest(dir, key: key) { object in
            var buckets = object["buckets"] as! [[String: Any]]
            buckets[0]["members"] = "999999"; object["buckets"] = buckets
        }
        let before = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
        let metadata = await store.metadata(); XCTAssertNotNil(metadata.error)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), before)
    }

    func testPersistedExclusionPurgesCataloguedRowsOnLoad() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        _ = await activeStore(dir, provider: provider)
        try rewriteManifest(dir, key: key) { object in
            var settings = object["settings"] as! [String: Any]
            settings["excludedApplications"] = ["owned.a"]; object["settings"] = settings
        }
        let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
        let state = await store.state(); XCTAssertNil(state.error)
        XCTAssertFalse(state.aggregates.contains { $0.entityID == "app:owned.a" })
        XCTAssertTrue(state.aggregates.contains { $0.entityID == "app:owned.b" })
        let names = await store.entities(); XCTAssertFalse(names.contains { $0.id == "app:owned.a" })
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let persisted = await reloaded.state(); XCTAssertEqual(try encoded(persisted), try encoded(state))
    }

    func testFutureManifestVersionFailsClosedAndPreservesBytes() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try HistoryEnvelope.seal(JSONEncoder().encode(Manifest(version: 5, settings: .init(retention: .week), segmentFiles: [])), using: key)
            .write(to: dir.appendingPathComponent("history.aesgcm"))
        let before = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm"))
        let store = HistoryStore(directory: dir, keyProvider: provider); await store.load()
        await store.updateSettings(.init(retention: .day))
        let state = await store.state(); XCTAssertNotNil(state.error)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")), before)
    }

    func testEveryWrittenFileIsCompressedCiphertextWithOwnerOnlyPermissions() async throws {
        let dir = location(); defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
        await store.updateSettings(.init(retention: .week, aliases: ["app:secret.app": "Secret Alias"]), now: now)
        let process = ProcessSample(identity: .init(bootID: "owned-format", pid: 1, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/Secret/App",
                                    name: "Secret", cpuPercent: 4, memoryBytes: 1024, memoryMethod: .footprint, projectPath: "/Secret/Project",
                                    applicationID: "secret.app", applicationName: "Secret", groupingReason: "fixture")
        for offset in [0.0, 5, 65] { await store.ingest(Snapshot(timestamp: now.addingTimeInterval(offset), processes: [process], availability: .available)) }
        await store.flush()
        let directoryMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertGreaterThan(files.count, 1)
        for file in files {
            let data = try Data(contentsOf: file)
            XCTAssertEqual(data.prefix(4), Data("AMZ1".utf8), file.lastPathComponent)
            XCTAssertFalse(data.contains(Data("Secret".utf8)))
            XCTAssertNotNil(try? HistoryEnvelope.open(data, using: key))
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
        }
        XCTAssertEqual(try manifest(dir, key: key).version, 4)
    }
}

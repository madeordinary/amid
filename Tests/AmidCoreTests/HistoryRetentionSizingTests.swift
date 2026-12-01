import XCTest
import CryptoKit
import Darwin
@testable import AmidCore

/// A deterministic synthetic Mac with roughly 800 application groups, shaped like the owner's 16 GB M1 host.
struct SyntheticRetentionHost {
    static let mebibyte: UInt64 = 1024 * 1024
    struct Group { var applicationID: String; var name: String; var executable: String; var processes: Int; var project: String? }
    var userApps: [Group]
    var daemons: [Group]
    let busyDaemons = 40
    let occasionalDaemons = 160
    init(daemonCount: Int = 765) {
        var apps = (0..<22).map { Group(applicationID: "bundle:/Applications/Owned Synthetic App \($0).app", name: "Owned Synthetic App \($0)",
                                        executable: "/Applications/Owned Synthetic App \($0).app/Contents/MacOS/Owned Synthetic App \($0)", processes: 1 + $0 % 4, project: nil) }
        apps.append(Group(applicationID: "bundle:/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", name: "Safari",
                          executable: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari", processes: 6, project: nil))
        for name in ["Mail", "Notes"] {
            apps.append(Group(applicationID: "bundle:/System/Applications/\(name).app", name: name, executable: "/System/Applications/\(name).app/Contents/MacOS/\(name)", processes: 1, project: nil))
        }
        userApps = apps
        daemons = (0..<daemonCount).map { index in
            switch index % 3 {
            case 0: let path = "/System/Library/PrivateFrameworks/OwnedSynthetic\(index).framework/Versions/A/Support/com.apple.owned-synthetic-daemon-\(index)"
                return Group(applicationID: "executable:" + path, name: "com.apple.owned-synthetic-daemon-\(index)", executable: path, processes: 1, project: nil)
            case 1: let path = "/usr/libexec/owned-synthetic-daemon-\(index)"
                return Group(applicationID: "executable:" + path, name: "owned-synthetic-daemon-\(index)", executable: path, processes: 1, project: nil)
            default: let path = "/System/Library/CoreServices/Owned Synthetic Agent \(index).app"
                return Group(applicationID: "bundle:" + path, name: "Owned Synthetic Agent \(index)", executable: path + "/Contents/MacOS/Owned Synthetic Agent \(index)", processes: 1, project: nil)
            }
        }
    }
    /// Stable pseudo-random value in 0..<1.
    static func noise(_ a: Int, _ b: Int) -> Double {
        var x = UInt64(bitPattern: Int64(a &* 73_856_093 ^ b &* 19_349_663)) &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9; x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB; x ^= x >> 31
        return Double(x % 1_000_000) / 1_000_000
    }
    private static func process(_ group: Group, pid: Int32, cpu: Double?, memory: UInt64?, project: String?) -> ProcessSample {
        ProcessSample(identity: .init(bootID: "owned-synthetic-retention", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0),
                      executable: group.executable, name: group.name, cpuPercent: cpu, memoryBytes: memory,
                      memoryMethod: memory == nil ? .unavailable : .footprint, projectPath: project,
                      applicationID: group.applicationID, applicationName: group.name, groupingReason: "Synthetic retention host")
    }
    /// `tick` advances once per sample; `day` rotates projects, a daily app and short-lived tools.
    func snapshot(at time: Date, tick: Int, cadence: Double, churn: Bool) -> Snapshot {
        var processes: [ProcessSample] = []; processes.reserveCapacity(900)
        var pid: Int32 = 100
        func next() -> Int32 { pid += 1; return pid }
        let day = churn ? tick / 1440 : 0
        for (index, group) in userApps.enumerated() {
            for helper in 0..<group.processes {
                let cpu = Self.noise(tick, index * 8 + helper) * (helper == 0 ? 18 : 4)
                processes.append(Self.process(group, pid: next(), cpu: cpu, memory: UInt64(60 + (index * 37 + helper * 11) % 700) * Self.mebibyte, project: nil))
            }
        }
        if churn && (tick % 1440) >= 480 && (tick % 1440) < 1080 {
            let path = "/Applications/Owned Daily Tool \(day).app"
            processes.append(Self.process(Group(applicationID: "bundle:" + path, name: "Owned Daily Tool \(day)", executable: path + "/Contents/MacOS/Tool", processes: 1, project: nil),
                                          pid: next(), cpu: 2, memory: 200 * Self.mebibyte, project: nil))
        }
        let node = Group(applicationID: "executable:/opt/homebrew/Cellar/node/22.11.0/bin/node", name: "node", executable: "/opt/homebrew/Cellar/node/22.11.0/bin/node", processes: 1, project: nil)
        let python = Group(applicationID: "executable:/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12", name: "python3.12",
                           executable: "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12", processes: 1, project: nil)
        for project in 0..<10 {
            // One project is replaced every two days, so project entities expire and appear over the month.
            let generation = churn ? (day + project * 2) / 20 : 0
            let path = "/Users/owner/Developer/owned-synthetic-project-\(project)-\(generation)"
            processes.append(Self.process(node, pid: next(), cpu: Self.noise(tick, 900 + project) * 6, memory: 120 * Self.mebibyte, project: path))
            processes.append(Self.process(python, pid: next(), cpu: Self.noise(tick, 950 + project) * 0.5, memory: 40 * Self.mebibyte, project: path))
        }
        for (index, group) in daemons.enumerated() {
            var cpu = Self.noise(tick, 2000 + index) * 0.6
            if index < busyDaemons { cpu = 1 + Self.noise(tick, 3000 + index) * 7 }
            else if index < busyDaemons + occasionalDaemons && churn && Self.noise(tick, 4000 + index) < 1.0 / 400 { cpu = 2 }
            processes.append(Self.process(group, pid: next(), cpu: index % 50 == 7 ? nil : cpu,
                                          memory: UInt64(1 + (index * 13) % 60) * Self.mebibyte, project: nil))
        }
        if churn && tick % 30 < 5 {
            // A short-lived tool from a temporary directory: a new busy entity every 30 minutes.
            let path = "/private/var/folders/zz/owned-synthetic/T/build-\(tick / 30)/tool"
            processes.append(Self.process(Group(applicationID: "executable:" + path, name: "tool", executable: path, processes: 1, project: nil),
                                          pid: next(), cpu: 30, memory: 300 * Self.mebibyte, project: nil))
        }
        var snapshot = Snapshot(timestamp: time, processes: processes, cadence: cadence, expectedCadence: cadence, availability: .available)
        snapshot.system.cpuPercent = 5 + Self.noise(tick, 1) * 30; snapshot.system.loadAverage = [2.1, 2.4, 2.6]
        snapshot.system.memory.active = 6 * 1024 * Self.mebibyte; snapshot.system.memory.swapUsed = 512 * Self.mebibyte; snapshot.system.memory.pressure = .normal
        return snapshot
    }
}

final class HistoryRetentionSizingTests: XCTestCase, @unchecked Sendable {
    private struct Manifest: Encodable {
        var version = 4; var settings = HistorySettings(retention: .month); var aggregates: [HistoryAggregate] = []
        var alerts: [AlertEvent] = []; var actions: [ActionRecord] = []; var shortenedByCap = false; var segmentFiles: [String]
    }
    private struct Catalog: Encodable { var version = 1; var entities: [Entity]; var buckets: [Bucket] }
    private struct Entity: Encodable { var token: Int; var id: String; var name: String; var latest: Date }
    private struct Bucket: Encodable { var path: String; var bytes: Int; var sha256: Data; var count: Int; var first: Date; var last: Date; var end: Date; var resolution: Double; var noncanonical: Bool; var members: String }
    private func bucketBytes(_ directory: URL, start: Date, resolution: Int) throws -> Int {
        let prefix = "bucket-\(Int64(start.timeIntervalSince1970))-\(resolution)-"
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(prefix) }
        XCTAssertEqual(files.count, 1)
        return try Data(contentsOf: try XCTUnwrap(files.first)).count
    }

    func testRealisticMinuteAndHourBucketsProjectThirtyDaysUnderBudget() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-sizing-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: dir, keyProvider: provider)
        let host = SyntheticRetentionHost()
        let hour = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 48 * 3600)
        await store.updateSettings(.init(retention: .month), now: hour)
        // One realistic minute at the default five-second cadence.
        for step in 0..<12 { await store.ingest(host.snapshot(at: hour.addingTimeInterval(Double(step) * 5), tick: step, cadence: 5, churn: false)) }
        await store.flush()
        let minuteRows = await store.history(entityID: "system", since: hour, until: hour).points.count
        XCTAssertEqual(minuteRows, 1)
        let minuteState = await store.state()
        let minuteEntities = minuteState.aggregates.filter { $0.start == hour && $0.resolution == 60 }
        XCTAssertEqual(minuteEntities.filter { $0.entityID == HistoryEntityID.other }.count, 1)
        XCTAssertLessThan(minuteEntities.count, 100, "About 800 groups fold to System, user apps, projects, active groups and one Other row.")
        let minuteBytes = try bucketBytes(dir, start: hour, resolution: 60)
        // The rest of the hour rotates ten of the forty active daemons every ten minutes, at a thirty-second cadence.
        var shifted = SyntheticRetentionHost()
        for second in stride(from: 60.0, to: 3600, by: 30) {
            if Int(second) % 600 == 0 { for slot in 0..<10 { shifted.daemons.swapAt(30 + slot, 40 + Int(second) / 60 + slot) } }
            await store.ingest(shifted.snapshot(at: hour.addingTimeInterval(second), tick: Int(second), cadence: 30, churn: false))
        }
        await store.ingest(host.snapshot(at: hour.addingTimeInterval(25 * 3600), tick: 0, cadence: 30, churn: false))
        await store.flush()
        let hourBytes = try bucketBytes(dir, start: hour, resolution: 3600)
        let hourState = await store.state()
        let hourRows = hourState.aggregates.filter { $0.start == hour && $0.resolution == 3600 }.count
        // A 30-day catalog: one summary per generation and a churning directory of about 1,700 entities, whose
        // member lists drift slowly from bucket to bucket.
        let names = (0..<(1440 + 696)).map { "bucket-\(1_800_000_000 + $0 * 60)-\($0 < 696 ? 3600 : 60)-\(UUID().uuidString).aesgcm" }
        let entities = (0..<1700).map { Entity(token: $0, id: "app:executable:/System/Library/PrivateFrameworks/OwnedSynthetic\($0).framework/Versions/A/Support/owned-daemon-\($0)", name: "owned-daemon-\($0)", latest: hour) }
        // The per-minute manifest lists generations; the hourly catalog adds a digest-bound summary for each.
        let manifestBytes = try HistoryEnvelope.seal(JSONEncoder().encode(Manifest(segmentFiles: names)), using: provider.key()).count
        func catalogBytes(minuteMembers: Int, hourMembers: Int) throws -> Int {
            let buckets = names.enumerated().map { index, path in
                let hourly = index < 696, count = hourly ? hourMembers : minuteMembers
                let members = Set((0..<count).map { ($0 * 7 + index / 30) % 1700 }).sorted().map { String($0) }.joined(separator: ",")
                let digest = Data(SHA256.hash(data: Data(path.utf8)))
                return Bucket(path: path, bytes: hourly ? hourBytes : minuteBytes, sha256: digest, count: count, first: hour, last: hour, end: hour.addingTimeInterval(hourly ? 3600 : 60), resolution: hourly ? 3600 : 60, noncanonical: false, members: members)
            }
            return try HistoryEnvelope.seal(JSONEncoder().encode(Catalog(entities: entities, buckets: buckets)), using: provider.key()).count
        }
        let catalog = try catalogBytes(minuteMembers: minuteEntities.count, hourMembers: hourRows)
        let projected = 1440 * minuteBytes + 696 * hourBytes + manifestBytes + catalog
        // Promotion lasts while a group keeps appearing, so long uptimes can promote many daemons. Bound the
        // extreme where every group is individual in every bucket.
        let worst = hour.addingTimeInterval(30 * 3600)
        for step in 0..<12 {
            var sample = host.snapshot(at: worst.addingTimeInterval(Double(step) * 5), tick: step, cadence: 5, churn: false)
            for index in sample.processes.indices { sample.processes[index].cpuPercent = 1.5 }
            await store.ingest(sample)
        }
        await store.flush()
        let worstBytes = try bucketBytes(dir, start: worst, resolution: 60)
        let worstRows = await store.state().aggregates.filter { $0.start == worst }.count
        let worstCatalog = try catalogBytes(minuteMembers: worstRows, hourMembers: worstRows)
        let worstProjected = (1440 + 696) * worstBytes + manifestBytes + worstCatalog
        print("AMID_SIZING minuteRows=\(minuteEntities.count) minuteBytes=\(minuteBytes) hourRows=\(hourRows) hourBytes=\(hourBytes) manifestBytes=\(manifestBytes) catalogBytes=\(catalog) projected30DayBytes=\(projected) projectedMiB=\(Double(projected) / 1_048_576) worstRows=\(worstRows) worstMinuteBytes=\(worstBytes) worstCatalogBytes=\(worstCatalog) worstProjectedMiB=\(Double(worstProjected) / 1_048_576)")
        XCTAssertLessThanOrEqual(projected, 175 * 1024 * 1024, "At least 30% headroom under the 250 MiB cap.")
        XCTAssertLessThanOrEqual(worstProjected, 250 * 1024 * 1024, "Even with every group promoted, 30 days fit without cap shortening.")
    }

    // MARK: - Opt-in thirty-day soak

    private struct SoakDescriptor: Codable { var end: Date; var directory: String }
    private struct SoakReport: Codable {
        var role: String; var simulatedDays: Int; var samples: Int; var generationSeconds: Double?
        var storageBytes: Int; var shortenedByCap: Bool; var aggregateCount: Int; var bucketFiles: Int
        var minuteRowsPerBucket: Double?; var hourRowsPerBucket: Double?; var entities: Int
        var loadSeconds: Double; var firstThirtyDayQuerySeconds: Double; var queryPoints: Int; var oldestPointAgeDays: Double
        var residentBeforeLoad: UInt64?; var residentAfterLoad: UInt64?; var footprintBeforeLoad: UInt64?; var footprintAfterLoad: UInt64?
        var lifetimePeakResidentBytes: Int64?
    }
    private static let soakKey = SymmetricKey(data: Data(repeating: 0x5a, count: 32))
    private func memory() -> (resident: UInt64?, footprint: UInt64?, peak: Int64?) {
        var basic = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let basicResult = withUnsafeMutablePointer(to: &basic) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        var vm = task_vm_info_data_t(); var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vm) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount) } }
        var usage = rusage()
        return (basicResult == KERN_SUCCESS ? basic.resident_size : nil, vmResult == KERN_SUCCESS ? vm.phys_footprint : nil,
                getrusage(RUSAGE_SELF, &usage) == 0 ? Int64(usage.ru_maxrss) : nil)
    }

    func testOptInThirtyDayRetentionSoak() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let role = environment["AMID_RETENTION_SOAK"], ["1", "load"].contains(role) else {
            throw XCTSkip("Opt-in 30-day retention soak; set AMID_RETENTION_SOAK=1 (generate and load) or AMID_RETENTION_SOAK=load with AMID_RETENTION_SOAK_DIRECTORY.")
        }
        let clock = ContinuousClock()
        func seconds(_ duration: Duration) -> Double { Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
        let provider = EphemeralHistoryKeyProvider(key: Self.soakKey)
        let days = 30, samples = days * 1440
        var directory: URL, end: Date, generationSeconds: Double?
        if role == "1" {
            directory = URL(fileURLWithPath: "/private/tmp/amid-owned-retention-soak-" + UUID().uuidString)
            end = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
            let start = end.addingTimeInterval(-Double(samples - 1) * 60)
            let host = SyntheticRetentionHost()
            let store = HistoryStore(directory: directory, keyProvider: provider)
            await store.updateSettings(.init(retention: .month), now: start)
            let began = clock.now
            var firstDayFootprint: UInt64?
            for tick in 0..<samples {
                // A daily lock clears RAM state, including promotions, as the app lifecycle does.
                if tick > 0 && tick % 1440 == 0 { await store.clearMemory() }
                await store.ingest(host.snapshot(at: start.addingTimeInterval(Double(tick) * 60), tick: tick, cadence: 60, churn: true))
                if tick % 1440 == 1439 {
                    let metadata = await store.metadata(), footprint = memory().footprint ?? 0
                    if firstDayFootprint == nil { firstDayFootprint = footprint }
                    // Standard error is unbuffered, so progress is visible while xctest output is redirected.
                    FileHandle.standardError.write(Data("AMID_RETENTION_SOAK day=\(tick / 1440 + 1) bytes=\(metadata.storageBytes) rows=\(metadata.aggregateCount) shortened=\(metadata.shortenedByCap) footprint=\(footprint) elapsed=\(seconds(began.duration(to: clock.now)))\n".utf8))
                    XCTAssertNil(metadata.error)
                }
            }
            // Back-to-back commits must not accumulate autoreleased temporaries (once measured at ~2 MB per commit).
            XCTAssertLessThan(memory().footprint ?? 0, (firstDayFootprint ?? 0) + 256 * 1024 * 1024)
            await store.flush()
            generationSeconds = seconds(began.duration(to: clock.now))
            try JSONEncoder().encode(SoakDescriptor(end: end, directory: directory.path)).write(to: URL(fileURLWithPath: directory.path + "-soak.json"))
        } else {
            let path = try XCTUnwrap(environment["AMID_RETENTION_SOAK_DIRECTORY"])
            guard path.hasPrefix("/private/tmp/amid-owned-retention-soak-"), !path.contains("..") else { XCTFail("Use an owned soak directory"); return }
            directory = URL(fileURLWithPath: path)
            end = try JSONDecoder().decode(SoakDescriptor.self, from: Data(contentsOf: URL(fileURLWithPath: path + "-soak.json"))).end
        }
        defer {
            if role == "1" && environment["AMID_RETENTION_SOAK_KEEP"] != "1" {
                try? FileManager.default.removeItem(at: directory); try? FileManager.default.removeItem(at: URL(fileURLWithPath: directory.path + "-soak.json"))
            }
        }
        let before = memory()
        let store = HistoryStore(directory: directory, keyProvider: provider, commitObserver: { _ in }, loadReferenceDate: end)
        let loadStart = clock.now
        await store.load()
        let loadSeconds = seconds(loadStart.duration(to: clock.now))
        let after = memory()
        let metadata = await store.metadata()
        XCTAssertNil(metadata.error)
        XCTAssertFalse(metadata.shortenedByCap, "30-day retention must fit the 250 MiB cap without shortening.")
        XCTAssertLessThanOrEqual(metadata.storageBytes, 250 * 1024 * 1024)
        let queryStart = clock.now
        let query = await store.history(entityID: "system", since: end.addingTimeInterval(-30 * 86400), until: end)
        let querySeconds = seconds(queryStart.duration(to: clock.now))
        XCTAssertNil(query.error)
        let oldest = try XCTUnwrap(query.points.first).start
        XCTAssertLessThanOrEqual(oldest, end.addingTimeInterval(-29 * 86400), "The oldest retained hour is close to 30 days old.")
        let entities = await store.entities().count
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("bucket-") }.count
        var minuteRows: Double?, hourRows: Double?
        if role == "1" {
            let state = await store.state()
            let minutes = state.aggregates.filter { $0.resolution == 60 }, hours = state.aggregates.filter { $0.resolution == 3600 }
            minuteRows = Double(minutes.count) / Double(max(1, Set(minutes.map(\.start)).count))
            hourRows = Double(hours.count) / Double(max(1, Set(hours.map(\.start)).count))
        }
        let report = SoakReport(role: role, simulatedDays: days, samples: samples, generationSeconds: generationSeconds, storageBytes: metadata.storageBytes,
                                shortenedByCap: metadata.shortenedByCap, aggregateCount: metadata.aggregateCount, bucketFiles: files,
                                minuteRowsPerBucket: minuteRows, hourRowsPerBucket: hourRows, entities: entities, loadSeconds: loadSeconds,
                                firstThirtyDayQuerySeconds: querySeconds, queryPoints: query.points.count, oldestPointAgeDays: end.timeIntervalSince(oldest) / 86400,
                                residentBeforeLoad: before.resident, residentAfterLoad: after.resident, footprintBeforeLoad: before.footprint,
                                footprintAfterLoad: after.footprint, lifetimePeakResidentBytes: after.peak)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(report), as: UTF8.self)
        print("AMID_RETENTION_SOAK_REPORT " + json)
        try Data(json.utf8).write(to: URL(fileURLWithPath: directory.path + "-\(role == "1" ? "generate" : "load")-report.json"))
    }
}

/// Opt-in per-minute commit cost on a realistic 30-day store, built directly as version 3 generations.
final class HistoryPersistCostTests: XCTestCase, @unchecked Sendable {
    func testOptInMinuteCommitCostOnThirtyDayStore() async throws {
        guard ProcessInfo.processInfo.environment["AMID_PERSIST_PROFILE"] == "1" else { throw XCTSkip("Opt-in commit cost profile; set AMID_PERSIST_PROFILE=1.") }
        let dir = URL(fileURLWithPath: "/private/tmp/amid-owned-persist-profile-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(); let key = try provider.key()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let end = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600)
        let host = SyntheticRetentionHost()
        let pool = (0..<1700).map { "app:executable:/System/Library/PrivateFrameworks/OwnedSynthetic\($0).framework/Versions/A/Support/owned-daemon-\($0)" }
        var files: [String] = []
        for index in 0..<(696 + 1440) {
            let hourly = index < 696
            let start = hourly ? end.addingTimeInterval(-86400 - Double(696 - index) * 3600) : end.addingTimeInterval(-Double(1440 - (index - 696)) * 60)
            let resolution: Double = hourly ? 3600 : 60
            var ids: [String] = ["system", "other"]
            ids += pool.prefix(150)
            let rotating: Int = hourly ? 50 : 40, shift: Int = index / 30 * 7
            for offset in 0..<rotating { ids.append(pool[150 + (shift + offset) % 1550]) }
            let rows = ids.enumerated().map { offset, id -> HistoryAggregate in
                var row = HistoryAggregate(entityID: id, name: "Owned \(offset)", start: start, resolution: resolution)
                row.samples = hourly ? 720 : 12; row.observedSeconds = resolution; row.cpuObservedSeconds = resolution; row.memoryObservedSeconds = resolution
                row.cpu.add(Double(offset % 7)); row.cpu.add(Double(offset % 5)); row.memory.add(Double(offset) * 1_048_576); row.memoryMethods = [.footprint]; row.cadences = [5]
                return row
            }
            let name = "bucket-\(Int64(start.timeIntervalSince1970))-\(Int(resolution))-\(UUID().uuidString).aesgcm"
            try HistoryEnvelope.seal(JSONEncoder().encode(rows), using: key).write(to: dir.appendingPathComponent(name)); files.append(name)
        }
        try HistoryFormatFixtures.legacySeal(JSONEncoder().encode(HistoryFormatFixtures.VersionThreeManifest(settings: .init(retention: .month), segmentFiles: files)), key: key)
            .write(to: dir.appendingPathComponent("history.aesgcm"))
        let clock = ContinuousClock()
        func seconds(_ duration: Duration) -> Double { Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
        let store = HistoryStore(directory: dir, keyProvider: provider, commitObserver: { _ in }, loadReferenceDate: end)
        var began = clock.now; await store.load(); let upgrade = seconds(began.duration(to: clock.now))
        let reloaded = HistoryStore(directory: dir, keyProvider: provider, commitObserver: { _ in }, loadReferenceDate: end)
        began = clock.now; await reloaded.load(); let load = seconds(began.duration(to: clock.now))
        var boundary: [Double] = [], within: [Double] = [], boundaryWall: [Double] = []
        for minute in 0..<120 {
            let time = end.addingTimeInterval(Double(minute) * 60 + 1)
            let first = await reloaded.profiledIngest(host.snapshot(at: time, tick: minute * 2, cadence: 30, churn: false))
            let second = await reloaded.profiledIngest(host.snapshot(at: time.addingTimeInterval(30), tick: minute * 2 + 1, cadence: 30, churn: false))
            boundary.append((first.cpuSeconds ?? .nan) * 1000); boundaryWall.append(first.wallSeconds * 1000); within.append((second.cpuSeconds ?? .nan) * 1000)
        }
        let metadata = await reloaded.metadata(); XCTAssertNil(metadata.error)
        func stats(_ values: [Double]) -> String {
            let sorted = values.sorted(); let mean = values.reduce(0, +) / Double(values.count)
            return String(format: "mean=%.2f median=%.2f p95=%.2f max=%.2f", mean, sorted[sorted.count / 2], sorted[Int(Double(sorted.count) * 0.95)], sorted.last!)
        }
        let manifestBytes = try Data(contentsOf: dir.appendingPathComponent("history.aesgcm")).count
        let catalogBytes = (try? Data(contentsOf: dir.appendingPathComponent("catalog.aesgcm")).count) ?? 0
        print("AMID_PERSIST_PROFILE generations=\(files.count) rows=\(metadata.aggregateCount) upgradeLoadSeconds=\(upgrade) loadSeconds=\(load) manifestBytes=\(manifestBytes) catalogBytes=\(catalogBytes) storageBytes=\(metadata.storageBytes)")
        print("AMID_PERSIST_PROFILE minuteBoundaryIngestCPUms \(stats(boundary)) wallms \(stats(boundaryWall))")
        print("AMID_PERSIST_PROFILE withinMinuteIngestCPUms \(stats(within))")
    }
}

import Foundation
import CryptoKit
import Darwin

enum HistoryCommitStage: Sendable { case generationWritten, generationsDurable, manifestDurable, catalogDurable }
enum HistoryMemoryStage: String, Sendable { case decoded, validated, assigned, decodeReturned, enforced, enforceReturned, grouped, encoded, written, indexReady, loadReturned }

public actor HistoryStore {
    /// Version 4 manifests and generations use the compressed `AMZ1` envelope; versions 1...3 still load. The manifest is
    /// committed every minute and lists exactly the committed generations.
    private struct Archive: Codable { var version: Int = 4; var settings: HistorySettings; var aggregates: [HistoryAggregate]; var alerts: [AlertEvent]; var actions: [ActionRecord]; var shortenedByCap: Bool; var segmentFiles: [String]? = nil
        /// Time of the last sample in the committed generations, so the next launch can record how long nothing was observed.
        var lastSample: Date? = nil
        var clock: ClockWatch? = nil }
    /// Launch cache in `catalog.aesgcm` (same envelope), written at most hourly and on flush, clear, exclusion, retention
    /// and cap changes. Each summary is bound to its generation by size and ciphertext SHA-256, so a stale catalog only
    /// costs decoding: a listed generation without a matching summary is decoded and described.
    private struct CatalogFile: Codable { var version: Int = 1; var entities: [CatalogEntity]; var buckets: [CatalogBucket] }
    /// `token` is only this catalog's member number for the entity.
    private struct CatalogEntity: Codable { var token: Int; var id: String; var name: String; var latest: Date }
    /// `members` lists entity tokens as comma-separated decimals: compact, and repeated lists compress well.
    private struct CatalogBucket: Codable { var path: String; var bytes: Int; var sha256: Data; var count: Int; var first: Date; var last: Date; var end: Date; var resolution: Double; var noncanonical: Bool; var uniform: Bool; var members: String }
    private let directory: URL
    private let keyProvider: any HistoryKeyProvider
    private let maxBytes: Int
    private let commitObserver: @Sendable (HistoryCommitStage) throws -> Void
    private let memoryObserver: (@Sendable (HistoryMemoryStage, Int, Int) -> Void)?
    private let loadReferenceDate: Date?
    private let clockReading: @Sendable () -> ClockWatch.Reading
    /// Kept in the manifest too, so quitting while the date is wrong changes nothing.
    private var clock: ClockWatch?
    private var sampleLead: (date: Date, seconds: TimeInterval)?
    private var settings = HistorySettings() {
        didSet { if settings.excludedApplications != oldValue.excludedApplications || settings.excludedProjects != oldValue.excludedProjects { exclusions = Exclusions(settings) } }
    }
    private var exclusions = Exclusions(HistorySettings())
    /// Exact exclusions, plus the ones that name a whole Simulator runtime or versioned tool: rows and alerts recorded under
    /// the older per-app or per-version IDs match those too.
    private struct Exclusions {
        let applications: Set<String>, projects: Set<String>, families: Set<String>
        init(_ settings: HistorySettings) {
            applications = settings.excludedApplications; projects = settings.excludedProjects
            families = applications.filter { $0.hasPrefix("simruntime:") || $0.contains("/" + ApplicationIdentity.anyVersion) }
        }
        func application(_ id: String) -> Bool { applications.contains(id) || (!families.isEmpty && families.contains(ApplicationIdentity.canonical(id))) }
        func entity(_ id: String) -> Bool { (id.hasPrefix("app:") && application(String(id.dropFirst(4)))) || (id.hasPrefix("project:") && projects.contains(String(id.dropFirst(8)))) }
    }
    /// What an exclusion change removes from saved history. Shared by the purge and by the question asked before it.
    private struct ExclusionChange {
        let exclusions: Exclusions, addedApps: Bool, addedProjects: Bool
        var adds: Bool { addedApps || addedProjects }
        init(from old: HistorySettings, to new: HistorySettings) {
            exclusions = Exclusions(new)
            addedApps = !new.excludedApplications.isSubset(of:old.excludedApplications)
            addedProjects = !new.excludedProjects.isSubset(of:old.excludedProjects)
        }
        /// Saved sums cannot subtract a newly excluded contribution, so an added exclusion purges those it may be part of.
        /// Including something again purges nothing: what was recorded without it stays true.
        func purges(_ id: String) -> Bool {
            adds && (exclusions.entity(id) || id == HistoryEntityID.other || (addedApps && id.hasPrefix("project:")) || (addedProjects && id.hasPrefix("app:")))
        }
    }
    private var aggregates: [HistoryAggregate] = []
    private var alerts: [AlertEvent] = []
    private var actions: [ActionRecord] = [] {
        didSet { if !actionOwners.isEmpty { let kept = Set(actions.map(\.id)); actionOwners = actionOwners.filter { kept.contains($0.key) } } }
    }
    private var recent: [Snapshot] = []
    private var recentIntervals: [Date: (seconds: Double, continuous: Bool)] = [:]
    private var recentHistoryCache: (entityID: String, values: [HistoryAggregate])?
    private var recentEntitiesCache: [String:String]?
    private var bytes = 0
    private var shortened = false
    /// Why saved history cannot be read or trusted. Recording, queries and commits stop until Retry or Clear.
    private var failure: String?
    /// Set while the last write or key read failed. Recording goes on, and every minute commit tries again.
    private var saveError: String?
    private var retriedMinute: Double?
    /// Exclusion changes whose deletions are not yet written.
    private var pendingPurges: [ExclusionChange] = []
    /// A write or key read that may work later, unlike data that does not authenticate or decode.
    private struct Unsaved: Error { var underlying: any Error }
    private var previous: Date?
    /// Time of the last sample added to the working minute, and of the last one held by a written generation.
    private var lastIngested: Date?
    private var savedThrough: Date?
    /// When set, nothing after this time was saved: the next recorded row carries the whole time since then as a gap.
    private var gapStart: Date?
    private var observationInterrupted = false
    // aggregates/index hold one mutable minute only; immutable archive values stay on disk.
    private var aggregateIndex: [String:Int] = [:]
    private struct Bucket {
        var path: String; var bytes: Int; var count: Int
        var first: Date; var last: Date; var end: Date; var resolution: Double
        var members: [Int]; var memberText: String; var migration: Bool; var noncanonical: Bool
        /// SHA-256 of the committed ciphertext; every later read must match it.
        var digest: Data
        /// Every row shares one start and resolution, so retention keeps or drops the generation whole.
        var uniform: Bool
    }
    private struct EntityRecord { var id: String; var name: String; var latest: Date }
    private var catalog: [String:Bucket] = [:]
    /// Rows in every cataloged generation; `setCatalog` and `resetDirectory` are the only places the catalog changes.
    private var catalogRows = 0
    private var tokens: [String:Int] = [:]
    private var entityRecords: [Int:EntityRecord] = [:]
    private var nextToken = 0
    private var workingCommittedIDs = Set<String>()
    private var workingName: String?
    private var revision: UInt64 = 0
    private var entityListCache: [HistoryEntity]?
    private var entityDirectoryBuilds = 0
    // Entity membership: committed generations containing each token, plus one for the working minute's rows.
    private var memberRefs: [Int:Int] = [:]
    private var workingMembers = Set<Int>()
    // Quiet system groups fold into one Other row unless recently active (RAM only; entity ID -> last seen).
    private static let promotionCPUPercent = 1.0
    private static let promotionMemoryBytes = 100.0 * 1024 * 1024
    private static let demotionSeconds: TimeInterval = 3600
    private var promoted: [String:Date] = [:]
    private struct CachedBucket { var generation: String; var points: [HistoryAggregate] }
    private struct QueryCache { var entity: String; var buckets: [String:CachedBucket] }
    private var queryCaches: [QueryCache] = []
    private var bucketReads = 0
    /// Generations decoded at launch because no digest-matched catalog summary described them.
    private var launchDecodes = 0
    private var stagedWrites = 0
    private var dirtySegments = Set<String>()
    private var excludedAlertIDs = Set<String>()
    /// The application each Stop record's target was previewed in. RAM only, never stored; cleared with the RAM ring.
    private var actionOwners: [UUID:String] = [:]
    /// Alerts removed by an exclusion change; an update evaluated before the change and recorded after it is refused.
    private var purgedAlertIDs = Set<UUID>()
    /// When an exclusion was last added, and a project's. An alert measured before it can still arrive afterwards.
    private var exclusionAddedAt: Date?
    private var projectExclusionAddedAt: Date?
    /// When saved history was last turned on after being Off. Nothing that began before it may be saved.
    private var recordingSince: Date?
    /// When an application exclusion was last added; a first low-activity alert whose evidence started before it must prove
    /// its owner, since its evaluation may have begun before the exclusion.
    private var appExclusionAddedAt: Date?
    /// Whether `settings` reflect disk: an authenticated manifest's, or committed since. Clear recovers preferences from the
    /// manifest only when this is false (its key was unavailable, or it could not be seen, when the store loaded).
    private var settingsLoaded = false
    /// False while the latest settings, and the deletions that belong to them, have not reached the disk.
    private var settingsSaved = true
    private var lastAlertWrite: Date?
    /// Wall-clock minute of the last full retention pass.
    private var enforcedMinute: Double?
    /// Data time of the last retention pass; the catalog's hourly clock.
    private var lastEnforced: Date?
    private var catalogDue = true
    private var catalogWrittenAt: Date?
    private var catalogBytes = 0
    /// Generations replaced or dropped since the last commit; commits delete exactly these. A full directory scan (stray
    /// `.cipher-*` files, generations orphaned by a failed commit) runs at load, clear and whenever the catalog is written.
    private var superseded = Set<String>()
    private var directoryScanDue = true
    /// Rows of the hourly generation that rollup last wrote, so the next minute's rollup need not decode it again.
    private var rolledHour: (path: String, rows: [HistoryAggregate])?
    public init(directory: URL, keyProvider: any HistoryKeyProvider = KeychainHistoryKeyProvider(), maxBytes: Int = 250 * 1024 * 1024) { self.directory = directory; self.keyProvider = keyProvider; self.maxBytes = max(1024,maxBytes); self.commitObserver = { _ in }; self.memoryObserver = nil; self.loadReferenceDate = nil; self.clockReading = { .now() } }
    init(directory: URL, keyProvider: any HistoryKeyProvider, maxBytes: Int = 250 * 1024 * 1024, commitObserver: @escaping @Sendable (HistoryCommitStage) throws -> Void, memoryObserver: (@Sendable (HistoryMemoryStage, Int, Int) -> Void)? = nil, loadReferenceDate: Date? = nil, clockReading: @escaping @Sendable () -> ClockWatch.Reading = { .now() }) { self.directory = directory; self.keyProvider = keyProvider; self.maxBytes = max(1024,maxBytes); self.commitObserver = commitObserver; self.memoryObserver = memoryObserver; self.loadReferenceDate = loadReferenceDate; self.clockReading = clockReading }
    private var file: URL { directory.appendingPathComponent("history.aesgcm") }
    private var catalogFile: URL { directory.appendingPathComponent("catalog.aesgcm") }
    public func load() {
        autoreleasepool { loadWithinPool() }
        memoryObserver?(.loadReturned, aggregateCount, 0)
    }
    private var aggregateCount: Int {
        catalogRows - (workingName.flatMap { catalog[$0]?.count } ?? 0) + aggregates.count
    }
    private func loadWithinPool() {
        // Only a manifest that is confirmed absent means a new store; any other lookup failure (say, no search permission)
        // shows the store unavailable, so a later first save cannot replace a manifest that was merely unreadable.
        var info = stat()
        guard lstat(file.path,&info) == 0 else { if errno != ENOENT { unavailable() }; return }
        let loadKey: SymmetricKey
        do { loadKey = try autoreleasepool { try decodeAndAssignArchive() } } catch { unavailable(); return }
        memoryObserver?(.decodeReturned, aggregateCount, 0)
        autoreleasepool { enforce(now:loadReferenceDate ?? clockReading().wall, using:loadKey) }
        guard failure == nil else { return }
        memoryObserver?(.enforced, aggregateCount, 0)
        memoryObserver?(.enforceReturned, aggregateCount, 0)
        // Loaded and usable; a failed launch commit is retried like any other.
        do { try autoreleasepool { try persist(using:loadKey) }; saveError = nil } catch { saveFailed() }
    }
    private func unavailable() {
        failure = "Encrypted history unavailable. Unlock Keychain or clear the app-owned store to recover. No plaintext fallback."
        clearQueryCache(); rolledHour = nil
    }
    private func saveFailed() {
        saveError = "Amid tries again every minute and will show any lost time as a gap. Check free disk space and that your login Keychain is unlocked. Nothing is written unencrypted."
        // Files written before the failure may be listed nowhere; the next successful commit scans for them.
        directoryScanDue = true
    }
    private func unsaved<T>(_ body: () throws -> T) throws -> T { do { return try body() } catch { throw Unsaved(underlying:error) } }
    /// Only a store without a manifest or written generations may create a key. Otherwise a missing key is a failed save, never
    /// a second key that would leave those files unreadable.
    private func currentKey() throws -> SymmetricKey {
        var info = stat()
        let isNew = catalog.isEmpty && lstat(file.path,&info) != 0 && errno == ENOENT
        return try unsaved { try isNew ? keyProvider.key() : keyProvider.existingKey() }
    }
    private func readBucket(_ bucket: Bucket, using key: SymmetricKey) throws -> [HistoryAggregate] {
        try JSONDecoder().decode([HistoryAggregate].self,from:openBucket(bucket,using:key))
    }
    /// One entity's rows. The generation is authenticated and digest-matched as a whole either way.
    private func readBucket(_ bucket: Bucket, entityID: String, using key: SymmetricKey) throws -> [HistoryAggregate] {
        let plain = try openBucket(bucket,using:key)
        return try HistoryRowScanner.rows(entityID:entityID,in:plain) ?? JSONDecoder().decode([HistoryAggregate].self,from:plain).filter { $0.entityID == entityID }
    }
    private func openBucket(_ bucket: Bucket, using key: SymmetricKey) throws -> Data {
        let url = directory.appendingPathComponent(bucket.path)
        try validateRegular(url)
        bucketReads += 1
        let data = try Data(contentsOf:url)
        guard data.count == bucket.bytes, Data(SHA256.hash(data:data)) == bucket.digest else { throw HistoryStorageError.invalidEnvelope }
        return try decrypt(data,using:key)
    }
    /// Times and resolutions an authenticated generation may carry; anything else fails closed instead of trapping.
    private static func plausible(_ time: Date) -> Bool { time.timeIntervalSince1970.isFinite && abs(time.timeIntervalSince1970) < 1e11 }
    private static func plausible(resolution: Double) -> Bool { resolution.isFinite && resolution > 0 && resolution <= 1e7 }
    private static func logicalName(start: Date, resolution: Double) -> String { "bucket-\(Int64(start.timeIntervalSince1970))-\(Int(resolution)).aesgcm" }
    /// Generation paths are the logical name itself or that name with a `-suffix` before the extension.
    private static func path(_ path: String, holds logical: String) -> Bool { path == logical || path.hasPrefix(String(logical.dropLast(7)) + "-") }
    private func describe(_ rows: [HistoryAggregate], path: String, bytes: Int, digest: Data) throws -> Bucket {
        // Same checks as comparing segment names and row ids, without formatting a string per row.
        struct RowKey: Hashable { var entityID: String; var start: Double; var resolution: Double }
        guard rows.allSatisfy({ Self.plausible($0.start) && Self.plausible(resolution:$0.resolution) }) else { throw HistoryStorageError.invalidEnvelope }
        guard let first = rows.first, rows.allSatisfy({ Int64($0.start.timeIntervalSince1970) == Int64(first.start.timeIntervalSince1970) && Int($0.resolution) == Int(first.resolution) }),
              Set(rows.map { RowKey(entityID:$0.entityID,start:$0.start.timeIntervalSince1970,resolution:$0.resolution) }).count == rows.count else { throw HistoryStorageError.invalidEnvelope }
        var members = Set<Int>()
        for row in rows {
            let token = token(for:row.entityID)
            members.insert(token)
            record(row, token:token)
        }
        let sorted = members.sorted()
        return Bucket(path:path,bytes:bytes,count:rows.count,first:rows.map(\.start).min()!,last:rows.map(\.start).max()!,end:rows.map { $0.start.addingTimeInterval($0.resolution) }.max()!,resolution:first.resolution,members:sorted,memberText:Self.memberText(sorted),migration:rows.contains { $0.requiresPersistenceMigration },noncanonical:rows.contains { hasSignedZero($0) || $0.resolution != 3600 || $0.start.timeIntervalSince1970 != floor($0.start.timeIntervalSince1970 / 3600) * 3600 },digest:digest,uniform:rows.allSatisfy { $0.start == first.start && $0.resolution == first.resolution })
    }
    private func decodeAndAssignArchive() throws -> SymmetricKey {
        try validateDirectory()
        let encrypted = try Data(contentsOf:file)
        guard HistoryEnvelope.hasKnownMagic(encrypted) else { throw HistoryStorageError.invalidEnvelope }
        let loadKey = try keyProvider.existingKey()
        let archive = try JSONDecoder().decode(Archive.self,from:decrypt(encrypted,using:loadKey))
        guard (1...4).contains(archive.version) else { throw HistoryStorageError.unsupportedVersion(archive.version) }
        // Preferences come from the authenticated manifest even if a generation then fails to load, so the app shows them and
        // Clear (the recovery path) re-commits them instead of deleting aliases, exclusions and retention.
        settings = archive.settings; settingsLoaded = true; settingsSaved = true; clock = archive.clock
        // No key or decoded row array is retained by the actor after this synchronous operation.
        resetDirectory(); nextToken = 0
        aggregates.removeAll(); aggregateIndex.removeAll(); workingName = nil; workingCommittedIDs.removeAll(); dirtySegments.removeAll(); stagedWrites = 0
        catalogDue = archive.version < 3; catalogBytes = 0; catalogWrittenAt = loadReferenceDate ?? Date()
        clearQueryCache()
        var candidate: [String:Bucket] = [:]
        // Version 4 lists committed generations exactly as version 3 did; both may reference legacy `AMID` buckets.
        if archive.version >= 3 {
            guard let files = archive.segmentFiles else { throw HistoryStorageError.invalidEnvelope }
            // A generation whose path, size and ciphertext SHA-256 match a catalog summary is trusted without decoding: the
            // authenticated catalog recorded exactly those bytes. Any other listed generation is decoded and described.
            var summaries: [String:CatalogBucket] = [:], remap: [Int:Int] = [:]
            if let catalogued = try readCatalog(using:loadKey) {
                for entity in catalogued.entities {
                    guard remap[entity.token] == nil, tokens[entity.id] == nil else { throw HistoryStorageError.invalidEnvelope }
                    let token = token(for:entity.id); remap[entity.token] = token
                    entityRecords[token] = EntityRecord(id:entity.id,name:entity.name,latest:entity.latest)
                }
                for bucket in catalogued.buckets { guard summaries.updateValue(bucket,forKey:bucket.path) == nil else { throw HistoryStorageError.invalidEnvelope } }
            } else { catalogDue = true }
            var matched = 0
            for name in files {
                guard name.hasPrefix("bucket-"), name.hasSuffix(".aesgcm"), !name.contains("/"), !name.contains("..") else { throw HistoryStorageError.invalidEnvelope }
                try autoreleasepool {
                    let url = directory.appendingPathComponent(name); try validateRegular(url)
                    let data = try Data(contentsOf:url)
                    let digest = Data(SHA256.hash(data:data))
                    let entry: Bucket
                    if let summary = summaries[name] {
                        // Committed generations are immutable under unique paths: different bytes at a catalogued path are
                        // tampering or corruption, not staleness.
                        guard summary.bytes == data.count, summary.sha256 == digest else { throw HistoryStorageError.invalidEnvelope }
                        entry = try catalogued(summary,remap:remap); matched += 1
                    } else {
                        let rows = try JSONDecoder().decode([HistoryAggregate].self,from:decrypt(data,using:loadKey))
                        launchDecodes += 1
                        entry = try describe(rows,path:name,bytes:data.count,digest:digest)
                    }
                    // A generation copied into another listed path cannot pass: its rows name a different logical bucket.
                    let logical = Self.logicalName(start:entry.first,resolution:entry.resolution)
                    guard Self.path(name,holds:logical), candidate[logical] == nil else { throw HistoryStorageError.invalidEnvelope }
                    candidate[logical] = entry
                }
            }
            // Rewrite the catalog after a load that had to decode, or that found summaries for generations no longer listed.
            if matched != files.count || matched != summaries.count { catalogDue = true }
        }
        // Inline old archives are the explicit one-time migration exception.
        guard archive.aggregates.allSatisfy({ Self.plausible($0.start) && Self.plausible(resolution:$0.resolution) }),
              Set(archive.aggregates.map(\.id)).count == archive.aggregates.count else { throw HistoryStorageError.invalidEnvelope }
        let inlineGroups = Dictionary(grouping:archive.aggregates,by:segmentName)
        for (logical,rows) in inlineGroups {
            if let entry = candidate[logical] {
                let persisted = try readBucket(entry,using:loadKey)
                guard Set((persisted + rows).map(\.id)).count == persisted.count + rows.count else { throw HistoryStorageError.invalidEnvelope }
            }
        }
        memoryObserver?(.decoded, candidate.values.reduce(0) { $0 + $1.count } + archive.aggregates.count, 0)
        memoryObserver?(.validated, candidate.values.reduce(0) { $0 + $1.count } + archive.aggregates.count, 0)
        alerts = archive.alerts; actions = archive.actions
        // App-keyed alerts follow current exclusions on load too (including legacy Simulator IDs under a runtime exclusion).
        alerts.removeAll { applicationExcluded($0.entityID) }
        for (logical,entry) in candidate { setCatalog(logical,entry) }
        shortened = archive.shortenedByCap; bytes = encrypted.count + catalogBytes + candidate.values.reduce(0) { $0 + $1.bytes }; failure = nil; saveError = nil
        // Time since the last saved sample is a gap (quit, restart, crash). Stores written before this was recorded use the
        // end of their newest row; read here because retention may next fold minutes into hours.
        let newest = archive.lastSample ?? (candidate.values.map(\.end) + archive.aggregates.map { $0.start.addingTimeInterval($0.resolution) }).max()
        lastIngested = nil; savedThrough = nil; gapStart = nil; previous = nil; pendingPurges.removeAll()
        if let retention = settings.retention, retention != .off, let newest, Self.plausible(newest) { savedThrough = newest; gapStart = newest }
        for (logical,rows) in inlineGroups {
            let existing = try catalog[logical].map { try readBucket($0,using:loadKey) } ?? []
            try stage(existing + rows, logical:logical, using:loadKey)
        }
        // Apply configured exclusions and schema defaults before publishing usable history. Membership identifies the
        // generations that hold an excluded entity, so the others are not read.
        let excludedTokens = settings.excludedApplications.isEmpty && settings.excludedProjects.isEmpty ? [] : Set(tokens.filter { excluded($0.key) }.map(\.value))
        for logical in catalog.keys.sorted() {
            let entry = catalog[logical]!
            if entry.migration || (!excludedTokens.isEmpty && entry.members.contains { excludedTokens.contains($0) }) {
                try autoreleasepool {
                    let rows = try readBucket(entry,using:loadKey).filter { !excluded($0.entityID) }
                    if entry.migration || rows.count != entry.count { try stage(rows,logical:logical,using:loadKey); catalogDue = true }
                }
            }
        }
        revision &+= 1; entityListCache = nil
        memoryObserver?(.assigned, aggregateCount, 0)
        return loadKey
    }
    public func metadata() -> HistoryMetadata {
        HistoryMetadata(settings:settings,alerts:alerts,actions:actions,aggregateCount:failure == nil ? aggregateCount : 0,storageBytes:bytes,shortenedByCap:shortened,error:failure ?? saveError,readable:failure == nil,settingsSaved:settingsSaved,revision:revision)
    }
    /// What saving `value` would delete from saved history, asked before a person confirms the change.
    public func deletionImpact(of value: HistorySettings, now: Date = Date()) -> HistoryDeletionImpact {
        var impact = HistoryDeletionImpact()
        guard failure == nil, let current = settings.retention, current != .off else { return impact }
        guard let retention = value.retention, retention != .off else {
            impact.everything = !memberRefs.isEmpty || !alerts.isEmpty || !actions.isEmpty
            return impact
        }
        let cutoff = trusted(now).addingTimeInterval(-retention.seconds)
        if retention.seconds < current.seconds, catalog.values.contains(where: { $0.first < cutoff }) || alerts.contains(where: { $0.updatedAt < cutoff }) || actions.contains(where: { $0.timestamp < cutoff }) { impact.olderThan = retention }
        let change = ExclusionChange(from:settings,to:value)
        guard change.adds else { return impact }
        impact.records = alerts.count { removes($0,change) } + actions.count { removes($0,change) }
        for token in memberRefs.keys {
            guard let id = entityRecords[token]?.id, change.purges(id) else { continue }
            if id.hasPrefix("app:") { impact.applications += 1 } else if id.hasPrefix("project:") { impact.projects += 1 } else { impact.quietProcesses = true }
        }
        return impact
    }
    /// Every entity with at least one retained row, named by its most recently observed row.
    /// Rebuilt only after a membership or name change; it never decrypts a bucket.
    public func entities() -> [HistoryEntity] {
        guard failure == nil else { return [] }
        if pendingPurges.isEmpty, let entityListCache { return entityListCache }
        // Until a deletion is written, only what was recorded since the change counts.
        func deleted(_ token: Int, _ id: String) -> Bool { !workingMembers.contains(token) && awaitingDeletion(id) }
        func rank(_ id: String) -> Int { id == HistoryEntityID.system ? 0 : id == HistoryEntityID.other ? 1 : 2 }
        let result = memberRefs.keys.compactMap { token in entityRecords[token].flatMap { deleted(token,$0.id) ? nil : HistoryEntity(id:$0.id,name:$0.name) } }
            .sorted { rank($0.id) == rank($1.id) ? $0.id < $1.id : rank($0.id) < rank($1.id) }
        entityDirectoryBuilds += 1
        entityListCache = pendingPurges.isEmpty ? result : nil; return result
    }
    func entityDirectoryDiagnostics() -> (builds: Int, memberTokens: Int) { (entityDirectoryBuilds, memberRefs.count) }
    private func token(for entityID: String) -> Int {
        if let existing = tokens[entityID] { return existing }
        let token = nextToken; nextToken += 1; tokens[entityID] = token; return token
    }
    /// Keeps the latest observed name; a changed name refreshes the cached directory.
    private func record(_ row: HistoryAggregate, token: Int) {
        guard entityRecords[token].map({ $0.latest <= row.start }) ?? true else { return }
        if entityRecords[token]?.name != row.name { entityListCache = nil }
        entityRecords[token] = EntityRecord(id:row.entityID,name:row.name,latest:row.start)
    }
    private func retainMember(_ token: Int) {
        let count = memberRefs[token, default:0]
        memberRefs[token] = count + 1
        if count == 0 { entityListCache = nil }
    }
    private func releaseMember(_ token: Int) {
        guard let count = memberRefs[token] else { return }
        if count > 1 { memberRefs[token] = count - 1 } else { memberRefs.removeValue(forKey:token); entityListCache = nil }
    }
    /// The only catalog mutation path, so membership counts stay exact. New members are retained before old ones
    /// are released: restaging a generation with the same entities is not a membership change.
    private func setCatalog(_ logical: String, _ entry: Bucket?) {
        let old = catalog[logical]
        catalogRows += (entry?.count ?? 0) - (old?.count ?? 0)
        if let entry { for token in entry.members { retainMember(token) }; catalog[logical] = entry } else { catalog.removeValue(forKey:logical) }
        if let old { for token in old.members { releaseMember(token) }; if old.path != entry?.path { superseded.insert(old.path); if old.path == rolledHour?.path { rolledHour = nil } } }
    }
    private func resetDirectory() {
        catalog.removeAll(); catalogRows = 0; tokens.removeAll(); entityRecords.removeAll(); memberRefs.removeAll(); workingMembers.removeAll(); entityListCache = nil
        superseded.removeAll(); directoryScanDue = true; rolledHour = nil
    }
    private static func memberText(_ members: [Int]) -> String { members.map { String($0) }.joined(separator:",") }
    /// A committed generation from a digest-matched catalog summary; tokens are renumbered for this process.
    private func catalogued(_ summary: CatalogBucket, remap: [Int:Int]) throws -> Bucket {
        guard Self.plausible(summary.first), Self.plausible(summary.last), Self.plausible(summary.end), Self.plausible(resolution:summary.resolution),
              summary.first <= summary.last, summary.last < summary.end, summary.count > 0, summary.count <= 10_000_000 else { throw HistoryStorageError.invalidEnvelope }
        var members: [Int] = []
        for part in summary.members.split(separator:",",omittingEmptySubsequences:false) {
            guard let old = Int(part), let token = remap[old] else { throw HistoryStorageError.invalidEnvelope }
            members.append(token)
        }
        members.sort()
        guard !members.isEmpty, summary.count >= members.count, zip(members,members.dropFirst()).allSatisfy({ $0 < $1 }) else { throw HistoryStorageError.invalidEnvelope }
        // A uniform summary claims one start and resolution for every row, so each member has exactly one row ending at
        // first + resolution; retention skips decoding it on that claim.
        if summary.uniform {
            guard summary.first == summary.last, summary.end == summary.first.addingTimeInterval(summary.resolution), summary.count == members.count else { throw HistoryStorageError.invalidEnvelope }
        }
        return Bucket(path:summary.path,bytes:summary.bytes,count:summary.count,first:summary.first,last:summary.last,end:summary.end,resolution:summary.resolution,members:members,memberText:Self.memberText(members),migration:false,noncanonical:summary.noncanonical,digest:summary.sha256,uniform:summary.uniform)
    }
    /// The launch catalog, or nil when absent, unauthenticated or of a format this build does not use. An authenticated but
    /// malformed catalog (including one missing either table) fails closed like any other store file.
    private func readCatalog(using key: SymmetricKey) throws -> CatalogFile? {
        catalogBytes = 0
        guard FileManager.default.fileExists(atPath:catalogFile.path) else { return nil }
        try validateRegular(catalogFile)
        let data = try Data(contentsOf:catalogFile)
        catalogBytes = data.count
        struct Version: Decodable { var version: Int }
        // The catalog is only a launch cache: bytes that do not authenticate (corruption, truncation, tampering) are treated
        // like a missing catalog, so every listed generation is decoded and verified on its own. Deleting the file has the
        // same effect, so failing here would protect nothing. Authenticated contents that do not decompress or decode, and
        // malformed summaries, still fail closed.
        guard HistoryEnvelope.hasKnownMagic(data) else { return nil }
        let plain: Data
        do { plain = try decrypt(data,using:key) } catch is CryptoKitError { return nil }
        guard try JSONDecoder().decode(Version.self,from:plain).version == 1 else { return nil }
        return try JSONDecoder().decode(CatalogFile.self,from:plain)
    }
    private func isMember(_ token: Int, of entry: Bucket) -> Bool {
        var low = 0, high = entry.members.count
        while low < high { let middle = (low + high) / 2; if entry.members[middle] < token { low = middle + 1 } else { high = middle } }
        return low < entry.members.count && entry.members[low] == token
    }
    public func clearQueryCache() { queryCaches.removeAll() }
    public func history(entityID: String, since: Date, until: Date) -> HistoryQuery {
        func reply(_ points: [HistoryAggregate], _ error: String?) -> HistoryQuery { HistoryQuery(entityID:entityID,since:since,until:until,points:points,revision:revision,error:error) }
        guard since.timeIntervalSince1970.isFinite, until.timeIntervalSince1970.isFinite, since <= until, until.timeIntervalSince(since).isFinite, until.timeIntervalSince(since) <= 30 * 86400 else { return reply([],"Invalid history range.") }
        guard failure == nil else { return reply([],failure) }
        guard let token = tokens[entityID] else { return reply([],nil) }
        let matching = awaitingDeletion(entityID) ? [:] : catalog.filter { $0.value.last >= since && $0.value.first <= until && $0.key != workingName && isMember(token,of:$0.value) }
        var cache = queryCaches.first { $0.entity == entityID } ?? QueryCache(entity:entityID,buckets:[:])
        cache.buckets = cache.buckets.filter { matching[$0.key] != nil }
        var key: SymmetricKey?
        do {
            for (logical,entry) in matching where cache.buckets[logical]?.generation != entry.path {
                if key == nil { key = try currentKey() }
                let points = try autoreleasepool { try readBucket(entry,entityID:entityID,using:key!) }
                cache.buckets[logical] = CachedBucket(generation:entry.path,points:points)
            }
            var points = cache.buckets.values.flatMap(\.points) + aggregates.filter { $0.entityID == entityID }
            points.removeAll { $0.start < since || $0.start > until }
            points.sort { $0.start == $1.start ? $0.resolution < $1.resolution : $0.start < $1.start }
            queryCaches.removeAll { $0.entity == entityID }; queryCaches.append(cache)
            if queryCaches.count > 2 { queryCaches.removeFirst() }
            return reply(points,nil)
        } catch is Unsaved {
            // The key could not be read just now. Nothing is wrong with the store, so recording goes on.
            return reply([],"Encrypted history could not be read. Unlock your login Keychain and try again.")
        } catch { unavailable(); return reply([],failure) }
    }
    /// Expensive diagnostics only: decoded archive rows are returned, never installed as resident state.
    public func state() -> HistoryState {
        var values: [HistoryAggregate] = []
        if failure == nil {
            do {
                var key: SymmetricKey?
                for (logical,entry) in catalog where logical != workingName {
                    if key == nil { key = try keyProvider.existingKey() }
                    values += try autoreleasepool { try readBucket(entry,using:key!) }.filter { !awaitingDeletion($0.entityID) }
                }
                let pending = workingName.map { dirtySegments.contains($0) } ?? false
                if pending {
                    values += aggregates.filter { workingCommittedIDs.contains($0.id) }
                    values.sort { $0.start < $1.start }
                    // Preserve the old diagnostic append order until the next durable flush.
                    values += aggregates.filter { !workingCommittedIDs.contains($0.id) }
                } else { values += aggregates; values.sort { $0.start < $1.start } }
            } catch { unavailable(); values.removeAll() }
        }
        return HistoryState(settings:settings,aggregates:values,alerts:alerts,actions:actions,recentSnapshots:recent,storageBytes:bytes,shortenedByCap:shortened,error:failure ?? saveError)
    }
    func launchDecodeCount() -> Int { launchDecodes }
    func pagingDiagnostics() -> (residentRows: Int, bucketReads: Int, cachedPoints: Int, buckets: Int, committedIDs: Int, entityDirectoryCount: Int) { (aggregates.count,bucketReads,queryCaches.reduce(0) { $0 + $1.buckets.values.reduce(0) { $0 + $1.points.count } },catalog.count,workingCommittedIDs.count,entityRecords.count) }
    /// Alerts and Stop records an added exclusion deletes. A record about one process (low activity, Stop) stays only if the RAM
    /// ring covers its whole lifetime and shows that process in permitted applications and projects only (a pid can exec into
    /// another app); the app also drops those open alerts from the alert engine, so an active one starts again as a new alert.
    private func removes(_ alert: AlertEvent, _ change: ExclusionChange) -> Bool {
        guard change.adds else { return false }
        if change.exclusions.application(alert.entityID) || alert.category.namesMemoryHolders { return true }
        switch alert.category {
        case .appCPU, .appMemoryGrowth: return change.addedProjects
        case .lowActivityServer: return change.addedProjects || !provablyPermitted(alert.entityID, since:alert.startedAt, change.exclusions)
        default: return false
        }
    }
    /// The app a Stop was previewed in counts too, even if the target later exec'd.
    private func removes(_ action: ActionRecord, _ change: ExclusionChange) -> Bool {
        change.adds && (change.addedProjects || (actionOwners[action.id].map(change.exclusions.application) ?? false) || !provablyPermitted(action.targetID, since:action.timestamp, change.exclusions))
    }
    public func updateSettings(_ value: HistorySettings, now: Date = Date()) {
        let change = ExclusionChange(from:settings,to:value)
        let exclusionsChanged = settings.excludedApplications != value.excludedApplications || settings.excludedProjects != value.excludedProjects
        // The catalog carries entity names, so exclusion and retention changes rewrite it in the same commit.
        if exclusionsChanged || settings.retention != value.retention { catalogDue = true }
        if settings != value { settingsSaved = false }
        // Nothing from while saving was off may be saved, and what turning it off deleted may not come back.
        if settings.retention == .off, value.retention != .off {
            purgedAlertIDs.formUnion(alerts.map(\.id)); alerts.removeAll(); actions.removeAll(); recordingSince = now
            // Only the time since then counts, not the reading that was already under way.
            if previous != nil { previous = now }
        }
        let removedAlerts = Set(alerts.filter { removes($0,change) }.map(\.id)), removedActions = Set(actions.filter { removes($0,change) }.map(\.id))
        settings = value; recentHistoryCache = nil; recentEntitiesCache = nil; clearQueryCache()
        if let latest = recent.last { excludedAlertIDs = excludedProcesses(in:latest) }
        if exclusionsChanged { promoted = promoted.filter { !excluded($0.key) }; entityListCache = nil }
        if value.retention == .off || value.retention == nil { lastIngested = nil; savedThrough = nil; gapStart = nil }
        if failure == nil, change.adds {
            // The current minute lives in memory, so it is cleaned at once; what it records from now on follows the new settings.
            aggregates.removeAll { change.purges($0.entityID) }; rebuildAggregateIndex()
            pendingPurges.append(change)
            do { try purge() } catch is Unsaved { saveFailed() } catch { unavailable() }
        }
        if change.addedApps { appExclusionAddedAt = now }
        if change.addedProjects { projectExclusionAddedAt = now }
        if change.adds { exclusionAddedAt = now }
        alerts.removeAll { removedAlerts.contains($0.id) }; purgedAlertIDs.formUnion(removedAlerts)
        actions.removeAll { removedActions.contains($0.id) }
        revision &+= 1
        enforce(now:now); save()
    }
    /// Removes what exclusion changes delete from written generations. A change stays pending until every affected one is
    /// rewritten. Nothing is committed before that (a commit would list excluded rows under the new settings), and no later
    /// minute is written either, so what was recorded after the change is never mistaken for what it deletes.
    private func purge() throws {
        guard !pendingPurges.isEmpty else { return }
        let affected = Set(tokens.filter { awaitingDeletion($0.key) }.map(\.value))
        var key: SymmetricKey?
        // Only generations holding an affected entity change; each is read and rewritten inside its own pool. The working
        // minute is last: it also holds what was recorded after the changes, which a retry must not find written and delete.
        let affectedNames = catalog.keys.filter { catalog[$0]!.members.contains { affected.contains($0) } }.sorted()
        for logical in affectedNames.filter({ $0 != workingName }) + affectedNames.filter({ $0 == workingName }) {
            if key == nil { key = try currentKey() }
            try autoreleasepool { _ = try stage(logical == workingName ? aggregates : readRows(logical,using:key!).filter { !awaitingDeletion($0.entityID) },logical:logical,using:key!) }
        }
        pendingPurges.removeAll(); entityListCache = nil
    }
    private func awaitingDeletion(_ id: String) -> Bool { pendingPurges.contains { $0.purges(id) } }
    /// Whether the RAM ring covers `since` onward and shows process-keyed `id` in a permitted application and project only.
    private func provablyPermitted(_ id: String, since: Date, _ exclusions: Exclusions) -> Bool {
        guard let oldest = recent.first?.timestamp, oldest <= since else { return false }
        var sighted = false
        for snapshot in recent {
            for process in snapshot.processes where id == process.id || id.hasPrefix(process.id + ":") {
                if exclusions.application(process.applicationID) || (process.projectPath.map { exclusions.projects.contains($0) } ?? false) { return false }
                sighted = true
            }
        }
        return sighted
    }
    /// Bundles outside Apple's system support folders are user-facing apps (including /System/Applications built-ins
    /// and Cryptex Safari) and always get their own row; other application groups need promotion.
    static func recordedIndividually(_ entityID: String) -> Bool {
        guard entityID.hasPrefix("app:bundle:") else { return false }
        let path = entityID.dropFirst(11)
        return !path.hasPrefix("/System/Library/") && !path.hasPrefix("/Library/Apple/")
    }
    /// Aliases are keyed by entity ID or raw application ID/project path; other IDs are never sliced.
    private func storedName(_ id: String, _ name: String) -> String {
        if let alias = settings.aliases[id] { return alias }
        let raw = id.hasPrefix("app:") ? id.dropFirst(4) : id.hasPrefix("project:") ? id.dropFirst(8) : nil
        return raw.flatMap { settings.aliases[String($0)] } ?? name
    }
    private func applicationExcluded(_ applicationID: String) -> Bool { exclusions.application(applicationID) }
    private func excluded(_ id: String) -> Bool { exclusions.entity(id) }
    /// Processes of excluded apps and projects. An app with processes in both kinds of project is not itself excluded.
    private func excludedProcesses(in snapshot: Snapshot) -> Set<String> {
        guard !settings.excludedApplications.isEmpty || !settings.excludedProjects.isEmpty else { return [] }
        return Set(snapshot.processes.filter { settings.excludedApplications.contains($0.applicationID) || ($0.projectPath.map { settings.excludedProjects.contains($0) } ?? false) }.map(\.id))
    }
    /// Opt-in own-current-thread timing around the unchanged synchronous ingestion path.
    public func profiledIngest(_ snapshot: Snapshot, applications: [ResourceGroup]? = nil, projects: [ResourceGroup]? = nil) -> OwnCurrentThreadMeasurement.Report {
        let measurement = OwnCurrentThreadMeasurement()
        ingest(snapshot, applications: applications, projects: projects)
        return measurement.report()
    }
    /// Same totals as ResourceGroup.cpuPercent/memoryBytes/partial and the measured memory-method set, in one pass.
    private static func summary(_ group: ResourceGroup) -> (cpu: Double?, memory: Double?, partial: Bool, methods: Set<MemoryMethod>) {
        var cpu = 0.0, cpuKnown = false, memory: UInt64 = 0, memoryKnown = false, partial = false, methods = Set<MemoryMethod>()
        for process in group.processes {
            if let value = process.cpuPercent { cpu += value; cpuKnown = true } else { partial = true }
            if let value = process.memoryBytes { memory += value; memoryKnown = true; methods.insert(process.memoryMethod) } else { partial = true }
        }
        return (cpuKnown ? cpu : nil, memoryKnown ? Double(memory) : nil, partial, methods)
    }
    /// Groups with excluded applications and projects removed, from groups already computed for one snapshot. An app group
    /// loses processes that run in an excluded project, and a project group loses processes of excluded apps; groups left
    /// empty disappear. Equivalent to regrouping the permitted processes.
    static func permitted(applications: [ResourceGroup], projects: [ResourceGroup], excludedApplications: Set<String>, excludedProjects: Set<String>) -> ([ResourceGroup], [ResourceGroup]) {
        func allowed(_ process: ProcessSample) -> Bool {
            !excludedApplications.contains(process.applicationID) && !(process.projectPath.map { excludedProjects.contains($0) } ?? false)
        }
        func filter(_ groups: [ResourceGroup], dropping excludedIDs: Set<String>) -> [ResourceGroup] {
            var result: [ResourceGroup] = []
            result.reserveCapacity(groups.count)
            for var group in groups where !excludedIDs.contains(group.id) {
                if group.processes.contains(where: { !allowed($0) }) { group.processes.removeAll { !allowed($0) } }
                if !group.processes.isEmpty { result.append(group) }
            }
            return result
        }
        return (filter(applications, dropping: excludedApplications), filter(projects, dropping: excludedProjects))
    }
    /// `applications`/`projects` may carry ResourceGroup.applications/projects already computed for this same snapshot.
    /// They are used only when nothing is excluded, because exclusions remove processes before grouping.
    public func ingest(_ snapshot: Snapshot, applications: [ResourceGroup]? = nil, projects: [ResourceGroup]? = nil) {
        guard settings.retention != nil else { return }
        _ = clockLead(at: snapshot)
        if let last = recent.last?.timestamp, snapshot.timestamp <= last {
            guard snapshot.timestamp < last else { return }
            // The clock was set back. What it called the last 15 minutes is no longer that, and recording goes on from here.
            recent.removeAll(); recentIntervals.removeAll(); promoted.removeAll(); previous = nil; observationInterrupted = true
            exclusionAddedAt = nil; projectExclusionAddedAt = nil; appExclusionAddedAt = nil; recordingSince = nil
        }
        // Nothing began later than now; a time still to come is left from before the clock was set back.
        func past(_ date: Date?) -> Date? { date.map { min($0, snapshot.timestamp) } }
        recordingSince = past(recordingSince); exclusionAddedAt = past(exclusionAddedAt); projectExclusionAddedAt = past(projectExclusionAddedAt); appExclusionAddedAt = past(appExclusionAddedAt); lastAlertWrite = past(lastAlertWrite)
        excludedAlertIDs = excludedProcesses(in:snapshot)
        var interval = previous.map { snapshot.timestamp.timeIntervalSince($0) } ?? (snapshot.expectedCadence ?? snapshot.cadence)
        var continuous = !observationInterrupted && !settings.paused && interval <= max(30,(snapshot.expectedCadence ?? snapshot.cadence) * 2.5) && snapshot.availability == .available
        observationInterrupted = false
        recentIntervals[snapshot.timestamp] = (interval, continuous)
        recent.append(snapshot); recent.removeAll { snapshot.timestamp.timeIntervalSince($0.timestamp) > 900 }
        recentIntervals = recentIntervals.filter { snapshot.timestamp.timeIntervalSince($0.key) <= 900 }
        recentHistoryCache = nil; recentEntitiesCache = nil
        defer { previous = snapshot.timestamp }
        guard !settings.paused, let retention = settings.retention, retention != .off, failure == nil else { return }
        let start = Date(timeIntervalSince1970:floor(snapshot.timestamp.timeIntervalSince1970 / 60) * 60)
        let logical = "bucket-\(Int64(start.timeIntervalSince1970))-60.aesgcm"
        if savedThrough == nil { savedThrough = previous ?? snapshot.timestamp }
        if workingName != logical {
            do {
                try purge()
                if let old = workingName, dirtySegments.contains(old) { try autoreleasepool { _ = try stage(aggregates,logical:old,using:currentKey()) }; dirtySegments.remove(old) }
            } catch is Unsaved {
                // That minute is lost. Its time becomes a gap, measured from the last sample a written generation holds.
                saveFailed(); dirtySegments.removeAll(); gapStart = savedThrough
            } catch { unavailable(); return }
            workingName = nil; aggregates.removeAll(); workingCommittedIDs.removeAll(); rebuildAggregateIndex()
            do {
                aggregates = try autoreleasepool { try catalog[logical].map { try readBucket($0,using:currentKey()) } ?? [] }
                aggregates.removeAll { awaitingDeletion($0.entityID) }
                workingName = logical; workingCommittedIDs = Set(aggregates.map(\.id)); rebuildAggregateIndex()
            } catch is Unsaved {
                // This minute's saved rows can't be read right now, and recording over them would lose them.
                saveFailed(); gapStart = gapStart ?? savedThrough; return
            } catch { unavailable(); return }
        }
        // Beyond the retention period nothing is left for a gap to follow.
        if let start = gapStart, start < snapshot.timestamp.addingTimeInterval(-retention.seconds) { gapStart = nil }
        // Unsaved time ends at this row. The 15-minute memory ring saw those samples, so only the saved row carries the gap.
        if let gapStart { interval = max(0,snapshot.timestamp.timeIntervalSince(gapStart)); continuous = false }
        var groups: [(String,String,Double?,Double?,Bool,Set<MemoryMethod>)] = [(HistoryEntityID.system,"System",snapshot.system.cpuPercent,snapshot.system.memory.active.map { Double($0) },snapshot.availability != .available,[])]
        // Exclusions are applied before grouping, so neither individual rows nor the Other sum can contain them.
        let applicationGroups: [ResourceGroup], projectGroups: [ResourceGroup]
        if settings.excludedApplications.isEmpty, settings.excludedProjects.isEmpty, let applications, let projects { applicationGroups = applications; projectGroups = projects }
        else if let applications, let projects {
            // Filter the groups already computed for this snapshot instead of regrouping every process: the same permitted
            // processes in the same groups, so totals are identical (ResourceGroupFilterTests).
            (applicationGroups, projectGroups) = Self.permitted(applications: applications, projects: projects,
                                                               excludedApplications: settings.excludedApplications, excludedProjects: settings.excludedProjects)
        } else {
            let permitted = snapshot.processes.filter { !settings.excludedApplications.contains($0.applicationID) && !($0.projectPath.map { settings.excludedProjects.contains($0) } ?? false) }
            var filtered = snapshot; filtered.processes = permitted
            applicationGroups = ResourceGroup.applications(filtered, sortedByMemory: false); projectGroups = ResourceGroup.projects(filtered, sortedByMemory: false)
        }
        groups.reserveCapacity(2 + applicationGroups.count + projectGroups.count)
        if !promoted.isEmpty { promoted = promoted.filter { snapshot.timestamp.timeIntervalSince($0.value) <= Self.demotionSeconds } }
        var quiet: (count: Int, cpu: Double?, memory: Double?, partial: Bool, methods: Set<MemoryMethod>) = (0, nil, nil, false, [])
        for group in applicationGroups {
            let id = "app:" + group.id, total = Self.summary(group)
            if Self.recordedIndividually(id) { groups.append((id,group.name,total.cpu,total.memory,total.partial,total.methods)); continue }
            // Promotion lasts one hour from the last sample at or above a threshold (PRD: "within the last hour").
            let active = (total.cpu ?? 0) >= Self.promotionCPUPercent || (total.memory ?? 0) >= Self.promotionMemoryBytes
            if active { promoted[id] = snapshot.timestamp }
            if active || promoted[id] != nil {
                groups.append((id,group.name,total.cpu,total.memory,total.partial,total.methods)); continue
            }
            quiet.count += 1
            if let cpu = total.cpu { quiet.cpu = (quiet.cpu ?? 0) + cpu }
            if let memory = total.memory { quiet.memory = (quiet.memory ?? 0) + memory }
            quiet.partial = quiet.partial || total.partial
            quiet.methods.formUnion(total.methods)
        }
        if quiet.count > 0 { groups.append((HistoryEntityID.other,localized("Other quiet processes"),quiet.cpu,quiet.memory,quiet.partial,quiet.methods)) }
        for group in projectGroups { let total = Self.summary(group); groups.append(("project:" + group.id,group.name,total.cpu,total.memory,total.partial,total.methods)) }
        // Every row in this minute shares the start, so the id suffix and the segment (== logical) are computed once.
        let idSuffix = ":\(start.timeIntervalSince1970):60.0"
        dirtySegments.insert(logical)
        for (id,name,cpu,memory,partial,methods) in groups {
            let index: Int
            let aggregateID = id + idSuffix
            if let existing = aggregateIndex[aggregateID] { index = existing }
            else {
                aggregates.append(HistoryAggregate(entityID:id,name:storedName(id,name),start:start,resolution:60)); index = aggregates.count - 1; aggregateIndex[aggregateID] = index
                let token = token(for:id)
                if workingMembers.insert(token).inserted { retainMember(token) }
                record(aggregates[index],token:token)
            }
            let duration = max(0, min(interval,60))
            if id == HistoryEntityID.system, continuous {
                let held = aggregates[index].observedSeconds
                if snapshot.system.loadAverage.count >= 3 { aggregates[index].load1.add(snapshot.system.loadAverage[0],seconds:duration,held:held); aggregates[index].load5.add(snapshot.system.loadAverage[1],seconds:duration,held:held); aggregates[index].load15.add(snapshot.system.loadAverage[2],seconds:duration,held:held) }
                aggregates[index].swap.add(snapshot.system.memory.swapUsed.map { Double($0) },seconds:duration,held:held); aggregates[index].pressureStates.insert(snapshot.system.memory.pressure)
            }
            aggregates[index].samples += 1; aggregates[index].cadences.insert(snapshot.cadence); aggregates[index].cadences = HistoryAggregate.cadenceBounds(aggregates[index].cadences); aggregates[index].partial = aggregates[index].partial || partial
            if continuous {
                aggregates[index].cpu.add(cpu,seconds:duration,held:aggregates[index].cpuObservedSeconds); aggregates[index].memory.add(memory,seconds:duration,held:aggregates[index].memoryObservedSeconds)
                aggregates[index].observedSeconds += duration
                if let cpu, cpu.isFinite { aggregates[index].cpuObservedSeconds += duration }
                if let memory, memory.isFinite { aggregates[index].memoryObservedSeconds += duration; aggregates[index].memoryMethods.formUnion(methods) }
            }
            else { aggregates[index].gapSeconds += max(0,interval) }
        }
        gapStart = nil; lastIngested = snapshot.timestamp
        revision &+= 1
        if previous == nil || floor(previous!.timeIntervalSince1970 / 60) != floor(snapshot.timestamp.timeIntervalSince1970 / 60) { enforce(now:snapshot.timestamp) }
        // Persist at minute boundaries: every raw sample remains in RAM only.
        if previous == nil || floor(previous!.timeIntervalSince1970 / 60) != floor(snapshot.timestamp.timeIntervalSince1970 / 60) { save() }
    }
    /// Selected-entity raw observations from the RAM ring only; never serialized.
    public func recentHistory(entityID: String) -> [HistoryAggregate] {
        if let cache = recentHistoryCache, cache.entityID == entityID { return cache.values }
        let values = recent.compactMap { snapshot -> HistoryAggregate? in
            let interval = recentIntervals[snapshot.timestamp] ?? (0, false)
            let resolution = max(0.001, snapshot.expectedCadence ?? snapshot.cadence)
            var name = "System"
            var cpu = snapshot.system.cpuPercent
            var memory = snapshot.system.memory.active.map { Double($0) }
            var methods = Set<MemoryMethod>()
            var partial = snapshot.availability != .available
            if entityID != "system" {
                let isApp = entityID.hasPrefix("app:")
                guard isApp || entityID.hasPrefix("project:") else { return nil }
                let rawID = String(entityID.dropFirst(isApp ? 4 : 8))
                var seen = Set<String>()
                let processes = snapshot.processes.filter {
                    (isApp ? $0.applicationID == rawID : $0.projectPath == rawID) && seen.insert($0.id).inserted
                }
                guard !processes.isEmpty else { return nil }
                let group = ResourceGroup(id:rawID,name:isApp ? processes[0].applicationName : URL(fileURLWithPath:rawID).lastPathComponent,processes:processes)
                name = settings.aliases[entityID] ?? settings.aliases[rawID] ?? group.name
                cpu = group.cpuPercent; memory = group.memoryBytes.map { Double($0) }; partial = partial || group.partial
                methods = Set(processes.filter { $0.memoryBytes != nil }.map(\.memoryMethod))
            }
            var value = HistoryAggregate(entityID:entityID,name:name,start:snapshot.timestamp,resolution:resolution)
            value.samples = 1; value.cadences = [snapshot.cadence]; value.partial = partial
            if interval.continuous {
                let duration = max(0,min(interval.seconds,resolution))
                value.observedSeconds = duration
                if let cpu, cpu.isFinite { value.cpuObservedSeconds = duration; value.cpu.add(cpu,seconds:duration,held:0) }
                if let memory, memory.isFinite { value.memoryObservedSeconds = duration; value.memory.add(memory,seconds:duration,held:0); value.memoryMethods = methods }
                if entityID == "system" {
                    if snapshot.system.loadAverage.count >= 3 { value.load1.add(snapshot.system.loadAverage[0],seconds:duration,held:0); value.load5.add(snapshot.system.loadAverage[1],seconds:duration,held:0); value.load15.add(snapshot.system.loadAverage[2],seconds:duration,held:0) }
                    value.swap.add(snapshot.system.memory.swapUsed.map { Double($0) },seconds:duration,held:0); value.pressureStates.insert(snapshot.system.memory.pressure)
                }
            } else { value.gapSeconds = max(0,interval.seconds) }
            return value
        }
        recentHistoryCache = (entityID,values)
        return values
    }
    /// Includes entities that exited during the bounded recent observation window.
    public func recentHistoryEntities() -> [String:String] {
        if let cache = recentEntitiesCache { return cache }
        var result = ["system":"System"]
        for snapshot in recent {
            for process in snapshot.processes {
                let appID = "app:" + process.applicationID
                result[appID] = settings.aliases[appID] ?? settings.aliases[process.applicationID] ?? process.applicationName
                if let path = process.projectPath {
                    let projectID = "project:" + path
                    result[projectID] = settings.aliases[projectID] ?? settings.aliases[path] ?? URL(fileURLWithPath:path).lastPathComponent
                }
            }
        }
        recentEntitiesCache = result
        return result
    }
    /// `applicationID`/`projectPath` are the previewed owner of the target, checked against exclusions but never stored.
    public func recordAction(_ record: ActionRecord, applicationID: String? = nil, projectPath: String? = nil) {
        guard !settings.paused, !excludedAlertIDs.contains(record.targetID), !settings.excludedApplications.contains(record.targetID), !settings.excludedProjects.contains(record.targetID),
              !(applicationID.map(applicationExcluded) ?? false), !(projectPath.map { settings.excludedProjects.contains($0) } ?? false) else { return }
        if let applicationID { actionOwners[record.id] = applicationID }
        actions.append(record); enforce(now:record.timestamp); if settings.retention != .off && settings.retention != nil && !settings.paused { save() }
    }
    /// Whether an alert follows the current exclusions and began after saving was turned on.
    private func accepts(_ value: AlertEvent) -> Bool {
        func precedes(_ date: Date?) -> Bool { date.map { value.updatedAt <= $0 } ?? false }
        if purgedAlertIDs.contains(value.id) || applicationExcluded(value.entityID) || recordingSince.map({ value.startedAt < $0 }) ?? false { return false }
        if value.category.namesMemoryHolders, precedes(exclusionAddedAt) { return false }
        if [.appCPU,.appMemoryGrowth].contains(value.category), precedes(projectExclusionAddedAt) { return false }
        return !excludedAlertIDs.contains(value.entityID) && !excludedAlertIDs.contains { value.entityID.hasPrefix($0 + ":") }
    }
    /// A reading that was already under way when an alert was dismissed doesn't bring it back.
    private func keepingDismissal(_ value: AlertEvent, at index: Int) -> AlertEvent {
        guard value.dismissedAt == nil, let dismissed = alerts[index].dismissedAt else { return value }
        var value = value; value.dismissedAt = dismissed; value.notificationEligible = false
        return value
    }
    /// Returns the alerts it kept. The others must not be sent as notifications either.
    @discardableResult public func recordAlerts(_ values: [AlertEvent]) -> [AlertEvent] {
        guard !settings.paused, !values.isEmpty else { return [] }
        let isImportant = values.contains { $0.notificationEligible || $0.recoveredAt != nil }
        var kept: [AlertEvent] = []
        for var value in values where accepts(value) {
            if let i = alerts.firstIndex(where: { $0.id == value.id }) { value = keepingDismissal(value, at: i); alerts[i] = value }
            else if value.observationSuspended { continue }
            else if value.category != .lowActivityServer || appExclusionAddedAt.map({ value.startedAt > $0 }) ?? true || provablyPermitted(value.entityID, since:value.startedAt, exclusions) { alerts.append(value) }
            else { continue }
            kept.append(value)
        }
        // An interrupted alert keeps the time it was last observed, which says nothing about now.
        if let now = values.filter({ !$0.observationSuspended }).map(\.updatedAt).max() {
            let writes = settings.retention != .off && settings.retention != nil && (isImportant || lastAlertWrite.map { now.timeIntervalSince($0) >= 60 } ?? true)
            // Bucket ends, the retention cutoff and the 24-hour rollup boundary are all minute-aligned, so a full pass made
            // strictly inside a wall-clock minute already does all bucket work for that minute; later passes in it only expire records.
            // The full pass always runs before a save and for Off/unset retention, where it is the RAM expiry.
            if writes || settings.retention == .off || settings.retention == nil || enforcedMinute != floor(now.timeIntervalSince1970 / 60) { enforce(now:now) }
            else { expireRecords(now:now) }
            if writes { save(); lastAlertWrite = now }
        }
        return kept
    }
    /// Changes alerts already recorded: dismissed, or no longer observed. Monitoring may be paused or the screen locked.
    public func amendAlerts(_ values: [AlertEvent]) {
        var changed = false
        for value in values {
            guard let i = alerts.firstIndex(where: { $0.id == value.id }) else { continue }
            // A reading recorded meanwhile knows more than an alert that was only interrupted.
            if value.dismissedAt == nil, alerts[i].recoveredAt != nil || alerts[i].updatedAt > value.updatedAt { continue }
            let value = keepingDismissal(value, at: i)
            if alerts[i] != value { alerts[i] = value; changed = true }
        }
        if changed, settings.retention != .off, settings.retention != nil { save() }
    }
    /// `date` as it would be had the clock not been moved ahead. The last sample's is compared with the time it was taken at:
    /// the clock may have been corrected since.
    private func trusted(_ date: Date) -> Date {
        date.addingTimeInterval(-(sampleLead.flatMap { $0.date == date ? $0.seconds : nil } ?? lead(clockReading())))
    }
    /// Seconds the Mac's clock was ahead of the time that really passed when this was sampled; 0 while it can be trusted.
    public func clockLead(at snapshot: Snapshot) -> TimeInterval {
        if let known = sampleLead, known.date == snapshot.timestamp { return known.seconds }
        var reading = clockReading()
        if let steady = snapshot.steadyTime { reading.wall = snapshot.timestamp; reading.steady = steady }
        let seconds = lead(reading)
        sampleLead = (snapshot.timestamp, seconds)
        return seconds
    }
    /// Now as it would be had the clock not been moved ahead, and on the clock nobody can set.
    public func trustedNow() -> (date: Date, steady: TimeInterval) {
        let reading = clockReading()
        return (reading.wall.addingTimeInterval(-lead(reading)), reading.steady)
    }
    private func lead(_ reading: ClockWatch.Reading) -> TimeInterval {
        var watch = clock ?? ClockWatch(reading)
        let lead = watch.lead(reading)
        clock = watch
        return lead
    }
    /// The record-expiry part of enforce for retained modes.
    private func expireRecords(now: Date) {
        guard failure == nil, let retention = settings.retention, retention != .off else { return }
        let cutoff = trusted(now).addingTimeInterval(-retention.seconds)
        alerts.removeAll { $0.updatedAt < cutoff }; actions.removeAll { $0.timestamp < cutoff }
    }
    /// Expires the RAM window, and tries a failed save again, even while collection is paused.
    @discardableResult public func expireRecent(now: Date = Date()) -> Bool {
        retryFailedSave(now:now)
        let oldCount = recent.count
        recent.removeAll { now.timeIntervalSince($0.timestamp) > 900 }
        var expired = expireSaved(now:now)
        if settings.retention == .off || settings.retention == nil {
            let kept = alerts.count + actions.count
            alerts.removeAll { now.timeIntervalSince($0.updatedAt) > 900 }; actions.removeAll { now.timeIntervalSince($0.timestamp) > 900 }
            expired = kept != alerts.count + actions.count
        }
        guard oldCount != recent.count else { return expired }
        let timestamps = Set(recent.map(\.timestamp))
        recentIntervals = recentIntervals.filter { timestamps.contains($0.key) }
        recentHistoryCache = nil; recentEntitiesCache = nil
        if recent.isEmpty { excludedAlertIDs.removeAll() }
        return true
    }
    /// Recording applies retention every minute by itself. Paused or locked nothing else would, so this does it hourly.
    private func expireSaved(now: Date) -> Bool {
        guard failure == nil, let retention = settings.retention, retention != .off, lastEnforced.map({ abs(trusted(now).timeIntervalSince($0)) >= 3600 }) ?? true else { return false }
        let before = (revision,alerts.count,actions.count)
        enforce(now:now)
        guard before != (revision,alerts.count,actions.count) else { return false }
        save()
        return true
    }
    public func suspendObservation() { observationInterrupted = true; clearQueryCache() }
    /// `records` says history is Off even if that choice has not been saved here yet, so alerts and actions go too.
    public func clearMemory(records: Bool = false) { clearQueryCache(); rolledHour = nil; recent.removeAll(); recentIntervals.removeAll(); recentHistoryCache = nil; recentEntitiesCache = nil; excludedAlertIDs.removeAll(); actionOwners.removeAll(); promoted.removeAll(); observationInterrupted = true; if records || settings.retention == .off || settings.retention == nil { alerts.removeAll(); actions.removeAll() } }
    private enum Saved { case settings(HistorySettings, SymmetricKey), nothing, refused }
    /// The committed manifest's preferences and the key it opened with, whatever an earlier failed save or interrupted Clear
    /// left in `failure`. `refused` means that macOS won't give the key or the file for now, as with a locked Keychain. A
    /// manifest that doesn't authenticate, or whose key no longer exists, never comes back, so it counts as nothing.
    private func savedPreferences() -> Saved {
        var info = stat()
        guard lstat(file.path,&info) == 0 else { return errno == ENOENT ? .nothing : .refused }
        let key: SymmetricKey
        do { key = try keyProvider.existingKey() }
        catch HistoryStorageError.keychain(errSecItemNotFound), HistoryStorageError.invalidKey { return .nothing }
        catch { return .refused }
        guard info.st_mode & S_IFMT == S_IFREG else { return .nothing }
        guard let data = try? Data(contentsOf:file) else { return .refused }
        struct Manifest: Decodable { var settings: HistorySettings }
        guard HistoryEnvelope.hasKnownMagic(data), let plain = try? decrypt(data,using:key), let saved = try? JSONDecoder().decode(Manifest.self,from:plain) else { return .nothing }
        return .settings(saved.settings,key)
    }
    public func refusesClear() -> Bool { if case .refused = savedPreferences() { true } else { false } }
    /// Deletes saved history and keeps the preferences, or refuses. `resettingPreferences` deletes them too, for a person whose
    /// Keychain never opens again.
    @discardableResult
    public func clear(resettingPreferences: Bool = false) -> HistoryClearResult {
        // Read once: a second look could fail after the first said yes, and then the files would go before the preferences are safe.
        let preferences = savedPreferences()
        if !resettingPreferences, case .refused = preferences { return HistoryClearResult(refused:true) }
        var saved: HistorySettings?, key: SymmetricKey?
        if case .settings(let settings, let opened) = preferences, (try? validateDirectory()) != nil { saved = settings; key = opened }
        // Preferences never loaded (the key was unavailable at launch) come from the manifest, migrated as an import would,
        // instead of committing defaults chosen meanwhile or deleting them. Loaded or since-committed ones stay as they are.
        var recovered: HistorySettings?
        if var saved, !settingsLoaded { saved = ExclusionMigration.settings(saved); settings = saved; settingsLoaded = true; recovered = saved }
        let readable = saved != nil
        aggregates.removeAll(); resetDirectory(); workingName = nil; workingCommittedIDs.removeAll(); clearQueryCache(); revision &+= 1
        if resettingPreferences { settings = HistorySettings(); settingsLoaded = false }
        alerts.removeAll(); actions.removeAll(); actionOwners.removeAll(); purgedAlertIDs.removeAll(); recent.removeAll(); recentIntervals.removeAll(); recentHistoryCache = nil; recentEntitiesCache = nil; excludedAlertIDs.removeAll(); promoted.removeAll(); previous = nil; lastIngested = nil; savedThrough = nil; gapStart = nil; pendingPurges.removeAll(); observationInterrupted = false; shortened = false; failure = nil; saveError = nil
        catalogDue = true; catalogBytes = 0; catalogWrittenAt = nil
        do {
            try validateDirectory()
            aggregateIndex.removeAll(); dirtySegments.removeAll(); stagedWrites = 0; bytes = 0
            if readable && settings.retention != nil {
                // Commit the empty manifest (settings kept) first; its full directory scan then deletes the old generations and
                // staging files, and the catalog is replaced or removed. An interruption leaves the old store or the cleared one.
                try persist(using:key)
            } else {
                // An unreadable store cannot be re-committed with its key, so Clear (its recovery path) deletes first.
                if FileManager.default.fileExists(atPath:directory.path) {
                    for name in try FileManager.default.contentsOfDirectory(atPath:directory.path) where name == "history.aesgcm" || name == "catalog.aesgcm" || name.hasPrefix("bucket-") || name.hasPrefix(".cipher-") {
                        try autoreleasepool { try FileManager.default.removeItem(at:directory.appendingPathComponent(name)) }
                    }
                }
                if settings.retention != nil { try persist() }
            }
            settingsLoaded = true; settingsSaved = true
        } catch { failure = "Could not clear the encrypted history store." }
        return HistoryClearResult(recovered:recovered)
    }
    /// The quit commit, and a retry after a failed save, also refresh the launch catalog. False when the latest settings, and
    /// what they delete, are still not on disk.
    @discardableResult public func flush() -> Bool { guard settings.retention != nil else { return true }; catalogDue = true; save(); return settingsSaved }
    private func readRows(_ logical: String, using key: SymmetricKey) throws -> [HistoryAggregate] {
        if logical == workingName { return aggregates }
        if let rolledHour, let entry = catalog[logical], entry.path == rolledHour.path { return rolledHour.rows }
        return try catalog[logical].map { try readBucket($0,using:key) } ?? []
    }
    @discardableResult
    private func stage(_ rows: [HistoryAggregate], logical: String, using key: SymmetricKey) throws -> [HistoryAggregate] {
        try install(prepare(rows,logical:logical,using:key),logical:logical)
    }
    /// Writes a generation without listing it, so several can be written before any catalog entry changes.
    private func prepare(_ rows: [HistoryAggregate], logical: String, using key: SymmetricKey) throws -> (rows: [HistoryAggregate], entry: Bucket?) {
        guard !rows.isEmpty else { return ([],nil) }
        let path = String(logical.dropLast(7)) + "-" + UUID().uuidString + ".aesgcm"
        // Rows written before version 4 may carry every measured cadence; keep only the displayed extremes.
        var rows = rows
        for index in rows.indices where rows[index].cadences.count > 2 { rows[index].cadences = HistoryAggregate.cadenceBounds(rows[index].cadences) }
        let data = try encrypt(rows,using:key)
        try unsaved {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try writeCiphertext(data,to:directory.appendingPathComponent(path))
            try commitObserver(.generationWritten)
        }
        var entry = try describe(rows,path:path,bytes:data.count,digest:Data(SHA256.hash(data:data)))
        entry.migration = false
        stagedWrites += 1
        return (rows,entry)
    }
    @discardableResult
    private func install(_ written: (rows: [HistoryAggregate], entry: Bucket?), logical: String) -> [HistoryAggregate] {
        let rows = written.rows
        if logical == workingName { savedThrough = lastIngested ?? savedThrough }
        guard let entry = written.entry else { setCatalog(logical,nil); if logical == workingName { aggregates.removeAll(); workingCommittedIDs.removeAll(); rebuildAggregateIndex() }; revision &+= 1; clearQueryCache(); return [] }
        setCatalog(logical,entry)
        if logical == workingName { aggregates = rows; rebuildAggregateIndex(); dirtySegments.remove(logical) }
        revision &+= 1
        return rows
    }
    private func merge(_ value: HistoryAggregate, into result: inout HistoryAggregate) {
        result.cpu.merge(value.cpu,seconds:value.cpuObservedSeconds,held:result.cpuObservedSeconds); result.memory.merge(value.memory,seconds:value.memoryObservedSeconds,held:result.memoryObservedSeconds)
        let seconds = value.observedSeconds, held = result.observedSeconds
        result.memoryMethods.formUnion(value.memoryMethods); result.cpuObservedSeconds += value.cpuObservedSeconds; result.memoryObservedSeconds += value.memoryObservedSeconds; result.metricCoverageEstimated = result.metricCoverageEstimated || value.metricCoverageEstimated; result.load1.merge(value.load1,seconds:seconds,held:held); result.load5.merge(value.load5,seconds:seconds,held:held); result.load15.merge(value.load15,seconds:seconds,held:held); result.swap.merge(value.swap,seconds:seconds,held:held); result.pressureStates.formUnion(value.pressureStates); result.samples += value.samples; result.observedSeconds += value.observedSeconds; result.gapSeconds += value.gapSeconds; result.cadences = HistoryAggregate.cadenceBounds(result.cadences.union(value.cadences)); result.partial = result.partial || value.partial
    }
    private func enforce(now: Date, using loadKey: SymmetricKey? = nil) {
        guard failure == nil else { return }
        let now = trusted(now)
        // Rollup eligibility (strict `<`) can still change after an exact minute boundary, so only a pass made strictly
        // inside a minute marks it complete.
        let minute = floor(now.timeIntervalSince1970 / 60)
        enforcedMinute = now.timeIntervalSince1970 > minute * 60 ? minute : nil
        lastEnforced = now
        guard let retention = settings.retention, retention != .off else { resetDirectory(); aggregates.removeAll(); aggregateIndex.removeAll(); workingName = nil; workingCommittedIDs.removeAll(); nextToken = 0; clearQueryCache(); alerts.removeAll { now.timeIntervalSince($0.updatedAt) > 900 }; actions.removeAll { now.timeIntervalSince($0.timestamp) > 900 }; return }
        let cutoff = now.addingTimeInterval(-retention.seconds)
        alerts.removeAll { $0.updatedAt < cutoff }; actions.removeAll { $0.timestamp < cutoff }
        do { try autoreleasepool {
            var key = loadKey
            func getKey() throws -> SymmetricKey { if let key { return key }; let fetched = try currentKey(); key = fetched; return fetched }
            if let name = workingName, dirtySegments.contains(name) {
                aggregates.removeAll { $0.start.addingTimeInterval($0.resolution) <= cutoff }; rebuildAggregateIndex()
                workingCommittedIDs.formIntersection(aggregates.map(\.id))
                if !aggregates.isEmpty { _ = try describe(aggregates,path:catalog[name]?.path ?? "",bytes:catalog[name]?.bytes ?? 0,digest:catalog[name]?.digest ?? Data()) }
            }
            for name in catalog.keys.sorted() {
                let entry = catalog[name]!
                if entry.end <= cutoff { setCatalog(name,nil); if name == workingName { aggregates.removeAll(); workingName = nil; workingCommittedIDs.removeAll(); rebuildAggregateIndex() }; revision &+= 1 }
                // A uniform generation that ends after the cutoff keeps every row, so it is not decoded every minute.
                else if entry.first < cutoff && !entry.uniform {
                    try autoreleasepool {
                        // Rows decoded for maintenance are re-filtered for exclusions before anything is restaged.
                        let rows = try readRows(name,using:getKey()).filter { $0.start.addingTimeInterval($0.resolution) > cutoff && !excluded($0.entityID) }
                        if rows.count != entry.count { try stage(rows,logical:name,using:getKey()) }
                    }
                }
            }
            let boundary = now.addingTimeInterval(-86400)
            var hours: [Int64:[String]] = [:]
            for (name,entry) in catalog where entry.first < boundary {
                let hour = Int64(floor(entry.first.timeIntervalSince1970 / 3600))
                hours[hour,default:[]].append(name)
            }
            for hour in hours.keys.sorted() {
                let names = hours[hour]!
                if names.count == 1, let entry = catalog[names[0]], entry.resolution == 3600, !entry.noncanonical, !entry.migration { continue }
                try autoreleasepool {
                var merged: [String:HistoryAggregate] = [:]
                var kept: [String:[HistoryAggregate]] = [:]
                for name in names.sorted(by: { catalog[$0]!.first == catalog[$1]!.first ? $0 < $1 : catalog[$0]!.first < catalog[$1]!.first }) {
                    for value in try readRows(name,using:getKey()) where !excluded(value.entityID) {
                        guard value.start < boundary else { kept[name,default:[]].append(value); continue }
                        let start = Date(timeIntervalSince1970:floor(value.start.timeIntervalSince1970 / 3600) * 3600)
                        let resultKey = value.entityID + ":" + String(start.timeIntervalSince1970)
                        var result = merged[resultKey] ?? HistoryAggregate(entityID:value.entityID,name:value.name,start:start,resolution:3600)
                        merge(value,into:&result); merged[resultKey] = result
                    }
                }
                // Merged hours are retained before their minutes are released, so rollup is not a membership change.
                let output = Dictionary(grouping:merged.values,by:segmentName)
                // Every file is written before the catalog changes: a write that fails half way must not leave an hour listed
                // beside the minutes it already contains, which the next pass would count again.
                let hourly = try output.map { (name: $0.key, written: try prepare($0.value,logical:$0.key,using:getKey())) }
                let minutes = try kept.map { (name: $0.key, written: try prepare($0.value,logical:$0.key,using:getKey())) }
                for hour in hourly { let staged = install(hour.written,logical:hour.name); if let entry = catalog[hour.name] { rolledHour = (entry.path, staged) } }
                for minute in minutes { install(minute.written,logical:minute.name) }
                for name in names where output[name] == nil && kept[name] == nil { setCatalog(name,nil); if name == workingName { aggregates.removeAll(); workingCommittedIDs.removeAll(); rebuildAggregateIndex() } }
                revision &+= 1
                }
            }
        } } catch is Unsaved { saveFailed() } catch { unavailable() }
    }
    private func rebuildAggregateIndex() {
        aggregateIndex.removeAll(keepingCapacity: true)
        aggregateIndex.reserveCapacity(aggregates.count)
        for index in aggregates.indices {
            let replaced = aggregateIndex.updateValue(index, forKey: aggregates[index].id)
            precondition(replaced == nil)
        }
        var members = Set<Int>(); members.reserveCapacity(aggregates.count)
        for row in aggregates { members.insert(token(for:row.entityID)) }
        for token in members where !workingMembers.contains(token) { retainMember(token) }
        for token in workingMembers where !members.contains(token) { releaseMember(token) }
        workingMembers = members
    }
    /// Commits drain their own autorelease pool: a busy actor executor may not, and each commit lists the store directory.
    private func save() {
        guard failure == nil, settings.retention != nil else { return }
        // Saved rows that no longer authenticate or decode will not on the next try either.
        do { try autoreleasepool { try purge() } } catch is Unsaved { saveFailed(); return } catch { unavailable(); return }
        do { try autoreleasepool { try persist() }; saveError = nil; settingsLoaded = true; settingsSaved = true } catch { saveFailed() }
    }
    /// Recording saves every minute by itself. Paused, locked or Off, nothing else would, and a deletion whose commit failed
    /// would stay on disk.
    private func retryFailedSave(now: Date) {
        let minute = floor(now.timeIntervalSince1970 / 60)
        guard saveError != nil, retriedMinute != minute else { return }
        retriedMinute = minute; save()
    }
    private func validateDirectory() throws {
        var info = stat()
        if lstat(directory.path,&info) == 0 { guard info.st_mode & S_IFMT == S_IFDIR else { throw HistoryStorageError.unsafePath } }
        if lstat(file.path,&info) == 0 { guard info.st_mode & S_IFMT == S_IFREG else { throw HistoryStorageError.unsafePath } }
        if lstat(catalogFile.path,&info) == 0 { guard info.st_mode & S_IFMT == S_IFREG else { throw HistoryStorageError.unsafePath } }
    }
    private func validateRegular(_ url: URL) throws {
        var info = stat(); guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw HistoryStorageError.unsafePath }
    }
    private func segmentName(_ value: HistoryAggregate) -> String { "bucket-\(Int64(value.start.timeIntervalSince1970))-\(Int(value.resolution)).aesgcm" }
    private func decrypt(_ data: Data, using key: SymmetricKey) throws -> Data { try HistoryEnvelope.open(data,using:key) }
    private func encrypt<T:Encodable>(_ value: T, using key: SymmetricKey) throws -> Data {
        // Without sorting, key order follows the per-process hash seed, and compressed sizes varied up to 2.7x between runs.
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try HistoryEnvelope.seal(encoder.encode(value),using:key)
    }
    private func hasSignedZero(_ value: HistoryAggregate) -> Bool {
        func negativeZero(_ value: Double) -> Bool { value == 0 && value.sign == .minus }
        return negativeZero(value.cpu.sum) || negativeZero(value.memory.sum) || negativeZero(value.load1.sum) || negativeZero(value.load5.sum) || negativeZero(value.load15.sum) || negativeZero(value.swap.sum) || negativeZero(value.observedSeconds) || negativeZero(value.gapSeconds) || negativeZero(value.cpuObservedSeconds) || negativeZero(value.memoryObservedSeconds)
    }
    private func persist(using loadKey: SymmetricKey? = nil) throws {
        try validateDirectory()
        let key = try loadKey ?? currentKey()
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path)
        if let name = workingName, dirtySegments.contains(name) { try stage(aggregates,logical:name,using:key) }
        var next = catalog
        let enabled = settings.retention != .off && settings.retention != nil
        if !enabled { next.removeAll() }
        // Sizing works on copies: a commit that fails must not lose what it would have evicted.
        var keptAlerts = alerts, keptActions = actions, capped = shortened
        memoryObserver?(.grouped, aggregateCount, 0)
        memoryObserver?(.encoded, aggregateCount, stagedWrites)
        func encodedManifest() throws -> Data {
            try encrypt(Archive(settings:settings,aggregates:[],alerts:enabled ? keptAlerts : [],actions:enabled ? keptActions : [],shortenedByCap:capped,segmentFiles:next.values.map(\.path).sorted(),lastSample:enabled ? savedThrough : nil,clock:clock),using:key)
        }
        // Built from the generations that survive sizing, so an evicted entity's ID and name never reach the catalog.
        func encodedCatalog() throws -> Data {
            let buckets = next.values.filter { !$0.migration }.sorted { $0.path < $1.path }
            var held = Set<Int>()
            for bucket in buckets { held.formUnion(bucket.members) }
            let entities = held.sorted().compactMap { token in entityRecords[token].map { CatalogEntity(token:token,id:$0.id,name:$0.name,latest:$0.latest) } }
            return try encrypt(CatalogFile(entities:entities,buckets:buckets.map { CatalogBucket(path:$0.path,bytes:$0.bytes,sha256:$0.digest,count:$0.count,first:$0.first,last:$0.last,end:$0.end,resolution:$0.resolution,noncanonical:$0.noncanonical,uniform:$0.uniform,members:$0.memberText) }),using:key)
        }
        let reference = lastEnforced ?? Date()
        var catalogData = enabled && (catalogDue || catalogWrittenAt.map { abs(reference.timeIntervalSince($0)) >= 3600 } ?? true) ? try encodedCatalog() : nil
        var manifest = try encodedManifest()
        var size = next.values.reduce(0) { $0 + $1.bytes }
        func total() -> Int { manifest.count + size + (catalogData?.count ?? (enabled ? catalogBytes : 0)) }
        // Without a catalog due, sizing assumes the previous catalog; measure the current one before evicting anything for it.
        if total() > maxBytes, enabled, catalogData == nil { catalogData = try encodedCatalog() }
        if total() > maxBytes {
            capped = true
            // Evict whole oldest generations in batches that cover the overflow, re-encoding once per batch: the manifest and
            // catalog only shrink as generations leave.
            let oldest = next.keys.sorted { next[$0]!.first < next[$1]!.first }
            var oldestIndex = 0
            while total() > maxBytes {
                var overflow = total() - maxBytes
                if oldestIndex < oldest.count {
                    while overflow > 0 && oldestIndex < oldest.count { let removed = next.removeValue(forKey:oldest[oldestIndex])!; size -= removed.bytes; overflow -= removed.bytes; oldestIndex += 1 }
                }
                else if !keptAlerts.isEmpty { keptAlerts.removeFirst() }
                else if !keptActions.isEmpty { keptActions.removeFirst() }
                else { throw HistoryStorageError.invalidEnvelope }
                manifest = try encodedManifest()
                if enabled { catalogData = try encodedCatalog() }
            }
        }
        // All provisional files are ciphertext; no full encoded archive is held in memory.
        try synchronizeDirectory()
        try commitObserver(.generationsDurable)
        try writeCiphertext(manifest,to:file)
        // The manifest is in place, so memory follows it now. If a later step fails, the next commit must not list a generation
        // whose file this one was about to delete.
        alerts = keptAlerts; actions = keptActions; shortened = capped
        let evicted = catalog.filter { next[$0.key] == nil }
        if !evicted.isEmpty { revision &+= 1 }
        for (name,entry) in evicted { superseded.insert(entry.path); setCatalog(name,nil) }
        if let name = workingName, catalog[name] == nil { aggregates.removeAll(); workingName = nil; workingCommittedIDs.removeAll(); rebuildAggregateIndex() }
        try synchronizeDirectory()
        try commitObserver(.manifestDurable)
        // The catalog follows the committed manifest and precedes garbage collection. Summaries are digest-bound, so a crash
        // on either side leaves a catalog that is current or stale (costing only decoding), never one that misdescribes bytes.
        if let catalogData {
            try writeCiphertext(catalogData,to:catalogFile)
            try synchronizeDirectory()
            try commitObserver(.catalogDurable)
        } else if !enabled, FileManager.default.fileExists(atPath:catalogFile.path) { try FileManager.default.removeItem(at:catalogFile) }
        let activePaths = Set(next.values.map(\.path))
        if directoryScanDue || catalogData != nil || !enabled {
            // Same immediate-children set (hidden entries included) as the URL listing, without building a URL per file.
            for name in try FileManager.default.contentsOfDirectory(atPath:directory.path) where (name.hasPrefix("bucket-") && !activePaths.contains(name)) || name.hasPrefix(".cipher-") { try FileManager.default.removeItem(at:directory.appendingPathComponent(name)) }
        } else {
            // Every generation this actor wrote and then replaced, plus anything sizing just evicted.
            for name in superseded where !activePaths.contains(name) {
                do { try FileManager.default.removeItem(at:directory.appendingPathComponent(name)) } catch CocoaError.fileNoSuchFile {}
            }
        }
        try synchronizeDirectory()
        memoryObserver?(.written, aggregateCount, stagedWrites)
        workingCommittedIDs = Set(aggregates.map(\.id))
        superseded.removeAll(); directoryScanDue = false
        if let catalogData { catalogBytes = catalogData.count; catalogDue = false; catalogWrittenAt = reference }
        else if !enabled { catalogBytes = 0; catalogDue = true }
        dirtySegments.removeAll(); stagedWrites = 0; bytes = manifest.count + size + catalogBytes
        // Forget entities without any retained row; membership counts make this linear in the directory size.
        entityRecords = entityRecords.filter { memberRefs[$0.key] != nil }; tokens = tokens.filter { memberRefs[$0.value] != nil }
        memoryObserver?(.indexReady, aggregateCount, 0)
    }
    private func synchronizeDirectory() throws {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    private func writeCiphertext(_ encoded: Data, to destination: URL) throws {
        let staging = directory.appendingPathComponent(".cipher-" + UUID().uuidString)
        let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor); try? FileManager.default.removeItem(at:staging) }
        try encoded.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor,buffer.baseAddress!.advanced(by:offset),buffer.count-offset)
                guard count > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += count
            }
        }
        guard fsync(descriptor) == 0, rename(staging.path,destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

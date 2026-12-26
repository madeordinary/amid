import Foundation

public enum Availability: String, Codable, Sendable {
    case available, unsupported, denied, gone, sleeping, stale, unavailable
}

public enum MemoryMethod: String, Codable, Sendable {
    case footprint = "Physical footprint"
    case rss = "Resident size (RSS)"
    case mixed = "Mixed footprint / RSS"
    case unavailable = "Unavailable"
}

public enum Pressure: String, Codable, Sendable {
    case normal, warning, critical, unknown
}

public struct ProcessIdentity: Hashable, Codable, Sendable, Identifiable {
    public var bootID: String
    public var pid: Int32
    public var uid: UInt32
    public var startSeconds: UInt64
    public var startMicroseconds: UInt64
    public var id: String { "\(bootID):\(uid):\(pid):\(startSeconds):\(startMicroseconds)" }
    public var startDate: Date { Date(timeIntervalSince1970: Double(startSeconds) + Double(startMicroseconds) / 1_000_000) }
    public init(bootID: String, pid: Int32, uid: UInt32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.bootID = bootID; self.pid = pid; self.uid = uid
        self.startSeconds = startSeconds; self.startMicroseconds = startMicroseconds
    }
    /// The boot ID is the same for every process a run observes, so hashing its 36 characters each time adds nothing.
    public func hash(into hasher: inout Hasher) { hasher.combine(pid); hasher.combine(uid); hasher.combine(startSeconds); hasher.combine(startMicroseconds) }
}

public struct Endpoint: Hashable, Codable, Sendable, Identifiable {
    public var address: String
    public var port: UInt16
    public var family: String
    public var scope: String
    public var id: String { "TCP:\(family):\(address):\(port)" }
    public init(address: String, port: UInt16, family: String, scope: String) {
        self.address = address; self.port = port; self.family = family; self.scope = scope
    }
}

public struct ProcessSample: Codable, Sendable, Identifiable {
    /// Everything about a process that rarely changes. Successive samples of a process share one copy, so keeping, grouping
    /// and publishing hundreds of them every few seconds copies one reference each instead of a dozen strings.
    private struct Details: Codable, Sendable {
        var identity: ProcessIdentity
        var executable: String
        var name: String
        var runtime: String?
        var workingDirectory: String?
        var projectPath: String?
        var applicationID: String
        var applicationName: String
        var groupingReason: String
        var endpoints: [Endpoint]
        var portAvailability: Availability
        var observedSince: Date
        var program: UInt64?
        /// Byte for byte, not Swift's canonical string equality: a changed name must never keep its old spelling.
        func isIdentical(to other: Details) -> Bool {
            func same(_ a: String?, _ b: String?) -> Bool { if let a, let b { sameBytes(a, b) } else { a == nil && b == nil } }
            return identity == other.identity && observedSince == other.observedSince && program == other.program && portAvailability == other.portAvailability
                && sameBytes(executable, other.executable) && sameBytes(name, other.name) && same(runtime, other.runtime)
                && same(workingDirectory, other.workingDirectory) && same(projectPath, other.projectPath)
                && sameBytes(applicationID, other.applicationID) && sameBytes(applicationName, other.applicationName)
                && sameBytes(groupingReason, other.groupingReason) && endpoints == other.endpoints
        }
    }
    private final class Shared: Sendable { let details: Details; init(_ details: Details) { self.details = details } }
    private var shared: Shared
    public var parentPID: Int32
    public var cpuPercent: Double?
    public var memoryBytes: UInt64?
    public var memoryMethod: MemoryMethod
    public var identity: ProcessIdentity { get { shared.details.identity } set { change { $0.identity = newValue } } }
    public var executable: String { get { shared.details.executable } set { change { $0.executable = newValue } } }
    public var name: String { get { shared.details.name } set { change { $0.name = newValue } } }
    public var runtime: String? { get { shared.details.runtime } set { change { $0.runtime = newValue } } }
    public var workingDirectory: String? { get { shared.details.workingDirectory } set { change { $0.workingDirectory = newValue } } }
    public var projectPath: String? { get { shared.details.projectPath } set { change { $0.projectPath = newValue } } }
    public var applicationID: String { get { shared.details.applicationID } set { change { $0.applicationID = newValue } } }
    public var applicationName: String { get { shared.details.applicationName } set { change { $0.applicationName = newValue } } }
    public var groupingReason: String { get { shared.details.groupingReason } set { change { $0.groupingReason = newValue } } }
    public var endpoints: [Endpoint] { get { shared.details.endpoints } set { change { $0.endpoints = newValue } } }
    public var portAvailability: Availability { get { shared.details.portAvailability } set { change { $0.portAvailability = newValue } } }
    public var observedSince: Date { get { shared.details.observedSince } set { change { $0.observedSince = newValue } } }
    /// Which program the process runs, whatever its file is called now: part of the UUID macOS keeps for it. Nil when unknown.
    public var program: UInt64? { get { shared.details.program } set { change { $0.program = newValue } } }
    private mutating func change(_ edit: (inout Details) -> Void) { var details = shared.details; edit(&details); shared = Shared(details) }
    /// Shares the earlier sample's copy when nothing in it has changed.
    mutating func shareDetails(with earlier: ProcessSample) {
        if shared !== earlier.shared, shared.details.isIdentical(to: earlier.shared.details) { shared = earlier.shared }
    }
    func sharesDetails(with other: ProcessSample) -> Bool { shared === other.shared }
    public var id: String { identity.id }
    public init(identity: ProcessIdentity, parentPID: Int32 = 0, executable: String, name: String,
                runtime: String? = nil, cpuPercent: Double? = nil, memoryBytes: UInt64? = nil,
                memoryMethod: MemoryMethod = .unavailable, workingDirectory: String? = nil,
                projectPath: String? = nil, applicationID: String, applicationName: String,
                groupingReason: String, endpoints: [Endpoint] = [], portAvailability: Availability = .unavailable,
                observedSince: Date = Date(), program: UInt64? = nil) {
        shared = Shared(Details(identity: identity, executable: executable, name: name, runtime: runtime, workingDirectory: workingDirectory,
                                projectPath: projectPath, applicationID: applicationID, applicationName: applicationName, groupingReason: groupingReason,
                                endpoints: endpoints, portAvailability: portAvailability, observedSince: observedSince, program: program))
        self.parentPID = parentPID; self.cpuPercent = cpuPercent; self.memoryBytes = memoryBytes; self.memoryMethod = memoryMethod
    }
    /// One flat object, as before the details were shared.
    private enum Keys: String, CodingKey { case parentPID, cpuPercent, memoryBytes, memoryMethod }
    public func encode(to encoder: any Encoder) throws {
        try shared.details.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(parentPID, forKey: .parentPID); try container.encodeIfPresent(cpuPercent, forKey: .cpuPercent)
        try container.encodeIfPresent(memoryBytes, forKey: .memoryBytes); try container.encode(memoryMethod, forKey: .memoryMethod)
    }
    public init(from decoder: any Decoder) throws {
        shared = Shared(try Details(from: decoder))
        let container = try decoder.container(keyedBy: Keys.self)
        parentPID = try container.decode(Int32.self, forKey: .parentPID); cpuPercent = try container.decodeIfPresent(Double.self, forKey: .cpuPercent)
        memoryBytes = try container.decodeIfPresent(UInt64.self, forKey: .memoryBytes); memoryMethod = try container.decode(MemoryMethod.self, forKey: .memoryMethod)
    }
}

public struct MemorySnapshot: Codable, Sendable {
    public var physical: UInt64? = nil
    public var active: UInt64? = nil
    public var inactive: UInt64? = nil
    public var wired: UInt64? = nil
    public var compressed: UInt64? = nil
    public var free: UInt64? = nil
    public var swapUsed: UInt64? = nil
    /// Anonymous pages minus purgeable pages, as Activity Monitor's "App Memory".
    public var appMemory: UInt64? = nil
    /// File-backed plus purgeable pages, as Activity Monitor's "Cached Files". The system can reclaim these.
    public var cachedFiles: UInt64? = nil
    public var pressure: Pressure = .unknown
    /// Activity Monitor's "Memory Used": app memory + wired + compressed. Nil unless every part was read.
    public var used: UInt64? {
        guard let appMemory, let wired, let compressed else { return nil }
        let (sum, overflow) = appMemory.addingReportingOverflow(wired)
        guard !overflow else { return nil }
        let (total, overflow2) = sum.addingReportingOverflow(compressed)
        return overflow2 ? nil : total
    }
    public init() {}
}

public struct VolumeSnapshot: Codable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var capacity: UInt64?
    public var available: UInt64?
    public var isStartup: Bool
    public var definition: String
    public init(id: String, name: String, capacity: UInt64?, available: UInt64?, isStartup: Bool, definition: String) {
        self.id = id; self.name = name; self.capacity = capacity; self.available = available
        self.isStartup = isStartup; self.definition = definition
    }
}

public struct InterfaceSnapshot: Codable, Sendable, Identifiable {
    public var id: String
    public var receivedBytesPerSecond: Double?
    public var sentBytesPerSecond: Double?
    public var isVirtual: Bool
    public init(id: String, receivedBytesPerSecond: Double?, sentBytesPerSecond: Double?, isVirtual: Bool) {
        self.id = id; self.receivedBytesPerSecond = receivedBytesPerSecond
        self.sentBytesPerSecond = sentBytesPerSecond; self.isVirtual = isVirtual
    }
}

public struct BatterySnapshot: Codable, Sendable {
    public var percent: Double?
    public var isCharging: Bool?
    public var onBattery: Bool?
    public var condition: String
    public init(percent: Double?, isCharging: Bool?, onBattery: Bool?, condition: String) {
        self.percent = percent; self.isCharging = isCharging; self.onBattery = onBattery; self.condition = condition
    }
}

public enum CollectionStatus: String, Codable, Sendable { case complete, partial, unavailable }

public struct SystemSnapshot: Codable, Sendable {
    public var cpuPercent: Double? = nil
    public var loadAverage: [Double] = []
    public var logicalCPUCount: Int = ProcessInfo.processInfo.processorCount
    public var memory: MemorySnapshot = .init()
    public var volumes: [VolumeSnapshot] = []
    public var interfaces: [InterfaceSnapshot] = []
    public var volumeCollectionStatus: CollectionStatus? = nil
    public var interfaceCollectionStatus: CollectionStatus? = nil
    public var battery: BatterySnapshot? = nil
    public var thermalState: String = "Unknown"
    public init() {}
}

public struct Snapshot: Codable, Sendable {
    public var timestamp: Date
    public var system: SystemSnapshot
    public var processes: [ProcessSample]
    public var enumeratedCount: Int
    public var inaccessibleCount: Int
    public var duration: Double
    public var cadence: Double
    public var expectedCadence: Double?
    public var availability: Availability
    public var notes: [String]
    /// This user's processes that are running but could not be read this time.
    public var unread: Set<ProcessIdentity>? = nil
    /// Every running process that could not be read this time, with its parent. Those macOS itself started are left out.
    public var unreadParents: [Int32: Int32]? = nil
    /// Seconds on a clock that counts through sleep and that nobody can set, for what depends on time passed.
    public var steadyTime: TimeInterval? = nil
    public init(timestamp: Date = Date(), system: SystemSnapshot = .init(), processes: [ProcessSample] = [],
                enumeratedCount: Int = 0, inaccessibleCount: Int = 0, duration: Double = 0,
                cadence: Double = 5, expectedCadence: Double? = nil, availability: Availability = .unavailable, notes: [String] = []) {
        self.timestamp = timestamp; self.system = system; self.processes = processes
        self.enumeratedCount = enumeratedCount; self.inaccessibleCount = inaccessibleCount
        self.duration = duration; self.cadence = cadence; self.expectedCadence = expectedCadence; self.availability = availability; self.notes = notes
    }
    public static var empty: Snapshot { Snapshot() }
}

public struct ResourceGroup: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var processes: [ProcessSample]
    public init(id: String, name: String, processes: [ProcessSample]) { self.id = id; self.name = name; self.processes = processes }
    // Allocation-free; same summation order as compactMap + reduce(0, +).
    public var cpuPercent: Double? {
        var sum = 0.0, known = false
        for process in processes { if let value = process.cpuPercent { sum += value; known = true } }
        return known ? sum : nil
    }
    public var memoryBytes: UInt64? {
        var sum: UInt64 = 0, known = false
        for process in processes { if let value = process.memoryBytes { sum += value; known = true } }
        return known ? sum : nil
    }
    public var memoryMethod: MemoryMethod {
        var first: MemoryMethod?
        for process in processes where process.memoryBytes != nil {
            if let first { if first != process.memoryMethod { return .mixed } } else { first = process.memoryMethod }
        }
        return first ?? .unavailable
    }
    /// Read without memory: macOS refused, unlike a CPU reading, which every new process lacks once.
    public var unread: Bool { processes.contains { $0.memoryBytes == nil } }
    public var partial: Bool { processes.contains { $0.cpuPercent == nil || $0.memoryBytes == nil } }
    public static func applications(_ snapshot: Snapshot, sortedByMemory: Bool = true) -> [ResourceGroup] {
        let groups = Dictionary(grouping: unique(snapshot.processes), by: \.applicationID).map {
            ResourceGroup(id: $0.key, name: $0.value.first?.applicationName ?? "Unknown", processes: $0.value)
        }
        return sortedByMemory ? memorySorted(groups) : groups
    }
    public static func projects(_ snapshot: Snapshot, sortedByMemory: Bool = true) -> [ResourceGroup] {
        let groups = Dictionary(grouping: unique(snapshot.processes).filter { $0.projectPath != nil }, by: { $0.projectPath! }).map {
            ResourceGroup(id: $0.key, name: URL(fileURLWithPath: $0.key).lastPathComponent, processes: $0.value)
        }
        return sortedByMemory ? memorySorted(groups) : groups
    }
    private static func memorySorted(_ groups: [ResourceGroup]) -> [ResourceGroup] {
        groups.map { (group: $0, memory: $0.memoryBytes ?? 0) }
            .sorted { $0.memory > $1.memory }.map(\.group)
    }
    /// Repeats are possible only in imported or hand-made snapshots, so the usual case returns the array it was given.
    private static func unique(_ processes: [ProcessSample]) -> [ProcessSample] {
        var ids = Set<Int32>(minimumCapacity: processes.count)
        if processes.allSatisfy({ ids.insert($0.identity.pid).inserted }) { return processes }
        var identities = Set<ProcessIdentity>()
        return processes.filter { identities.insert($0.identity).inserted }
    }
}

/// What kind of software a group is, from its grouping evidence only (bundle or executable path, recognized runtime).
/// Display-only: it never changes grouping, totals, history or Stop eligibility.
public enum GroupKind: String, Sendable, CaseIterable, Identifiable {
    case app, developer, system, background
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .app: localized("App")
        case .developer: localized("Developer tool")
        case .system: localized("macOS")
        case .background: localized("Background")
        }
    }
    /// Short plural titles for a filter control.
    public var filterTitle: String {
        switch self {
        case .app: localized("Apps")
        case .developer: localized("Developer")
        case .system: localized("macOS")
        case .background: localized("Background")
        }
    }
    private static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/usr/lib/", "/sbin/", "/bin/", "/Library/Apple/", "/private/var/db/"]
    private static let developerPrefixes = ["/opt/homebrew/", "/usr/local/", "/opt/local/", "/nix/"]
    public static func of(applicationID id: String, runtime: String?) -> GroupKind {
        if id.hasPrefix("simruntime:") { return .developer }
        if id.hasPrefix("bundle:") {
            // Built-in apps live in /System/Applications or a Cryptex (Safari); system services in /System/Library.
            let path = id.dropFirst(7)
            return path.hasPrefix("/System/Library/") || path.hasPrefix("/Library/Apple/") ? .system : .app
        }
        guard id.hasPrefix("executable:") else { return .background }
        if runtime != nil { return .developer }
        let path = id.dropFirst(11)
        if systemPrefixes.contains(where: { path.hasPrefix($0) }) { return .system }
        if developerPrefixes.contains(where: { path.hasPrefix($0) }) { return .developer }
        // Home-directory tools (~/.local/bin, ~/.cargo/bin…) are developer tools; app support helpers are background.
        if path.hasPrefix("/Users/") && !path.contains("/Library/") { return .developer }
        return .background
    }
}

extension ResourceGroup {
    /// Kind of an application group; the first recognized runtime among its processes wins.
    public var kind: GroupKind { GroupKind.of(applicationID: id, runtime: processes.lazy.compactMap(\.runtime).first) }
}

/// The stable form of an application ID. Two kinds of path change without the software changing, so they are left out of it:
/// a Simulator runtime's per-boot mount path (`simruntime:iOS 27.2.simruntime`), and the version folder of a tool installed
/// once per version, written as `*` (`executable:/opt/homebrew/Cellar/node/*/bin/node`). Other IDs are unchanged, and a
/// second pass is a no-op. The sampler and the exclusion migration share it, so an exclusion always names what is sampled.
public enum ApplicationIdentity {
    static let anyVersion = "*"
    public static func canonical(_ id: String) -> String {
        let prefix: String
        if id.hasPrefix("bundle:") { prefix = "bundle:" } else if id.hasPrefix("executable:") { prefix = "executable:" } else { return id }
        let components = id.dropFirst(prefix.count).split(separator: "/")
        if let runtime = components.first(where: { $0.hasSuffix(".simruntime") }) { return "simruntime:" + runtime }
        let last = components.count - 1
        let versions = components.indices.filter { isVersion(components[$0], in: components, at: $0, fileName: prefix == "executable:" && $0 == last) }
        guard !versions.isEmpty else { return id }
        let tool = versions.lazy.compactMap { claudeTool(components, version: $0) }.first
        let path = (tool ?? components[...]).indices.map { versions.contains($0) ? anyVersion : String(components[$0]) }.joined(separator: "/")
        return tool == nil ? prefix + "/" + path : "executable:/" + path + "/" + anyVersion
    }
    /// The first version component of an executable or outer bundle path, as shown to a person.
    static func version(in components: [Substring], executable: Bool) -> (index: Int, text: String)? { versions(in: components, executable: executable).first }
    static func versions(in components: [Substring], executable: Bool) -> [(index: Int, text: String)] {
        components.indices.filter { isVersion(components[$0], in: components, at: $0, fileName: executable && $0 == components.count - 1) }
            .map { ($0, String(components[$0].prefix { $0 != "@" })) }
    }
    /// Claude Code keeps releases as `…/claude/versions/<version>` or `…/claude/versions/bundles/<version>@…/claude.app`;
    /// both are the same tool. A program nested deeper keeps its own identity.
    static func claudeTool(_ components: [Substring], version index: Int) -> ArraySlice<Substring>? {
        let bundled = index >= 1 && components[index - 1] == "bundles"
        let versions = bundled ? index - 2 : index - 1
        guard versions >= 1, components[versions] == "versions", components[versions - 1] == "claude" else { return nil }
        guard bundled ? components.count >= index + 2 && components[index + 1] == "claude.app" : components.count == index + 1 else { return nil }
        return components[...versions]
    }
    /// A folder counts when its whole name is a version; an executable only directly inside a `versions` folder, so two
    /// unrelated programs with numeric names never merge.
    private static func isVersion(_ component: Substring, in components: [Substring], at index: Int, fileName: Bool) -> Bool {
        (!fileName || (index >= 1 && components[index - 1] == "versions")) && isVersion(component)
    }
    /// `22.11.0`, `v24.1.0`, `28.1_2` (a Homebrew revision) or, with at least three numbers, `2.1.358@build` and
    /// `0.179.0-aarch64-apple-darwin`. Never `python3.12`, `7.2-server` or an application bundle.
    static func isVersion(_ component: Substring) -> Bool {
        guard !component.hasSuffix(".app") else { return false }
        var rest = component.utf8[...]
        if rest.first == UInt8(ascii: "v") { rest = rest.dropFirst() }
        func digits(_ bytes: inout Substring.UTF8View.SubSequence) -> Bool {
            let end = bytes.firstIndex { !(48...57).contains($0) } ?? bytes.endIndex
            defer { bytes = bytes[end...] }
            return end != bytes.startIndex
        }
        guard digits(&rest) else { return false }
        var numbers = 1
        while rest.first == UInt8(ascii: ".") {
            var next = rest.dropFirst()
            guard digits(&next) else { return false }
            rest = next; numbers += 1
        }
        guard numbers >= 2 else { return false }
        guard let separator = rest.first else { return true }
        if separator == UInt8(ascii: "_") {
            var revision = rest.dropFirst()
            if digits(&revision), revision.isEmpty { return true }
        }
        return numbers >= 3 && "-+_@".utf8.contains(separator)
    }
}

/// Saved preferences keyed by an application ID that has since become stable (`ApplicationIdentity`). An exclusion widens to
/// the whole runtime or tool (privacy errs toward excluding more), and no legacy ID is left to re-exclude it after the person
/// includes it again. A second migration is a no-op.
public enum ExclusionMigration {
    public static func applications(_ excluded: Set<String>) -> Set<String> { Set(excluded.map(ApplicationIdentity.canonical)) }
    static func oldestFirst(_ ids: some Sequence<String>) -> [String] {
        // By version, not by whole path: a tool's newer layout can sort before its older one.
        func versions(_ id: String) -> [String] { ApplicationIdentity.versions(in: id.drop { $0 != "/" }.split(separator: "/"), executable: id.contains("executable:")).map(\.text) }
        func older(_ lhs: String, _ rhs: String) -> Bool {
            let left = versions(lhs), right = versions(rhs)
            for (a, b) in zip(left, right) {
                let order = a.compare(b, options: .numeric)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return left.count == right.count ? lhs < rhs : left.count < right.count
        }
        return ids.sorted(by: older)
    }
    /// Custom names follow their application; the newest version's name wins, unless the stable ID already has one.
    static func aliases(_ aliases: [String: String]) -> [String: String] {
        var result = aliases
        for id in oldestFirst(aliases.keys) {
            let raw = id.hasPrefix("app:") ? String(id.dropFirst(4)) : id
            let stable = (id.hasPrefix("app:") ? "app:" : "") + ApplicationIdentity.canonical(raw)
            guard stable != id else { continue }
            result.removeValue(forKey: id)
            if aliases[stable] == nil { result[stable] = aliases[id] }
        }
        return result
    }
    public static func settings(_ value: HistorySettings) -> HistorySettings {
        var result = value
        result.excludedApplications = applications(value.excludedApplications); result.aliases = aliases(value.aliases)
        return result
    }
}

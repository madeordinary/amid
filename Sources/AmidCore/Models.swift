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
    public init(bootID: String, pid: Int32, uid: UInt32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.bootID = bootID; self.pid = pid; self.uid = uid
        self.startSeconds = startSeconds; self.startMicroseconds = startMicroseconds
    }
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
    public var identity: ProcessIdentity
    public var parentPID: Int32
    public var executable: String
    public var name: String
    public var runtime: String?
    public var cpuPercent: Double?
    public var memoryBytes: UInt64?
    public var memoryMethod: MemoryMethod
    public var workingDirectory: String?
    public var projectPath: String?
    public var applicationID: String
    public var applicationName: String
    public var groupingReason: String
    public var endpoints: [Endpoint]
    public var portAvailability: Availability
    public var observedSince: Date
    public var id: String { identity.id }
    public init(identity: ProcessIdentity, parentPID: Int32 = 0, executable: String, name: String,
                runtime: String? = nil, cpuPercent: Double? = nil, memoryBytes: UInt64? = nil,
                memoryMethod: MemoryMethod = .unavailable, workingDirectory: String? = nil,
                projectPath: String? = nil, applicationID: String, applicationName: String,
                groupingReason: String, endpoints: [Endpoint] = [], portAvailability: Availability = .unavailable,
                observedSince: Date = Date()) {
        self.identity = identity; self.parentPID = parentPID; self.executable = executable; self.name = name
        self.runtime = runtime; self.cpuPercent = cpuPercent; self.memoryBytes = memoryBytes
        self.memoryMethod = memoryMethod; self.workingDirectory = workingDirectory; self.projectPath = projectPath
        self.applicationID = applicationID; self.applicationName = applicationName; self.groupingReason = groupingReason
        self.endpoints = endpoints; self.portAvailability = portAvailability; self.observedSince = observedSince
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
    private static func unique(_ processes: [ProcessSample]) -> [ProcessSample] {
        var ids = Set<ProcessIdentity>()
        return processes.filter { ids.insert($0.identity).inserted }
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

/// Exclusions saved before Simulator runtimes became one group named the runtime by path or an app or daemon inside it
/// (`bundle:/…/iOS 27.2.simruntime`, `bundle:/…/iOS 27.2.simruntime/…/News.app`, `executable:/…/iOS 27.2.simruntime/…/locationd`).
/// Grouping now uses `simruntime:iOS 27.2.simruntime`, so each such ID is replaced by that runtime ID: the exclusion widens to
/// the whole runtime (privacy errs toward excluding more), and no legacy ID is left to re-exclude it after the user
/// includes it again. Other IDs are unchanged, so a second migration is a no-op.
public enum ExclusionMigration {
    /// The Simulator runtime group that replaced a legacy per-app ID inside a `.simruntime` bundle, or nil for any other ID.
    public static func runtimeID(_ applicationID: String) -> String? {
        guard applicationID.hasPrefix("bundle:") || applicationID.hasPrefix("executable:"),
              let runtime = applicationID.split(separator: "/").first(where: { $0.hasSuffix(".simruntime") }) else { return nil }
        return "simruntime:" + runtime
    }
    public static func applications(_ excluded: Set<String>) -> Set<String> {
        var result = excluded
        for id in excluded {
            guard let runtime = runtimeID(id) else { continue }
            result.remove(id)
            result.insert(runtime)
        }
        return result
    }
}

import Foundation
import Darwin
import IOKit.ps
import CAmid

private func cString<T>(_ value: T) -> String {
    var copy = value
    return withUnsafePointer(to: &copy) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
}
/// True when the NUL-terminated C array holds exactly `string`'s UTF-8 bytes; then decoding it would yield those same bytes.
func cStringHasBytes<T>(_ value: inout T, of string: String) -> Bool {
    withUnsafeBytes(of: &value) { raw in
        guard let length = raw.firstIndex(of: 0), string.utf8.count == length else { return false }
        return string.utf8.elementsEqual(UnsafeRawBufferPointer(rebasing: raw[..<length]))
    }
}

public enum ProjectAttribution {
    public static let markers = [".git", "Package.swift", "package.json", "pyproject.toml", "Cargo.toml", "go.mod"]
    /// Explicit containing roots win; otherwise checks marker existence within twelve ancestors.
    public static func root(for workingDirectory: String, boundaries: [String] = []) -> String? {
        var markerCache: [String: Bool] = [:]
        return root(for: workingDirectory, boundaries: boundaries, markerCache: &markerCache)
    }
    static func root(for workingDirectory: String, boundaries: [String], markerCache: inout [String: Bool], profile: SamplerProfile? = nil) -> String? {
        guard workingDirectory.hasPrefix("/") else { return nil }
        var current = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        // The whole disk is never a project: every process would belong to it, and Stop trusts this answer.
        let limits = Set(boundaries.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }).subtracting(["/"])
        if let explicit = limits.filter({ current == $0 || current.hasPrefix($0 == "/" ? "/" : $0 + "/") }).max(by: { $0.count < $1.count }) { return explicit }
        for _ in 0..<12 {
            let hasMarker: Bool
            if let cached = markerCache[current] { profile?.count(.markerCacheHit); hasMarker = cached }
            else { profile?.count(.markerCacheMiss); hasMarker = markers.contains(where: { profile?.count(.markerAccess); return ((current == "/" ? "/" : current + "/") + $0).withCString { Darwin.access($0, F_OK) == 0 } }); markerCache[current] = hasMarker }
            if hasMarker { return current }
            if limits.contains(current) || current == "/" { break }
            guard let separator = current.lastIndex(of: "/") else { break }
            current = separator == current.startIndex ? "/" : String(current[..<separator])
        }
        return nil
    }
}

/// Dispatch reports changes; there is no assumed normal state before the first event.
private final class MemoryPressureObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Pressure = .unknown
    private let queue = DispatchQueue(label: "Amid.memory-pressure")
    private lazy var source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
    init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = self.source.data
            self.lock.lock()
            self.value = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : event.contains(.normal) ? .normal : .unknown
            self.lock.unlock()
        }
        source.resume()
    }
    deinit { source.cancel() }
    func current() -> Pressure { lock.lock(); defer { lock.unlock() }; return value }
    /// After sleep the last event may be stale; the level sysctl remains the primary reading. Running the reset on the
    /// handler's serial queue orders it after any handler already in progress, so a stale level can't overwrite it.
    func reset() { queue.sync { lock.lock(); value = .unknown; lock.unlock() } }
}

public actor Sampler {
    /// Full reads every process's metadata on every sample. Incremental reads counters every sample and refreshes
    /// path, working directory, project and listening ports per process when it is new, young, renamed or stale.
    public enum CollectionMode: Sendable, Equatable {
        case full
        case incremental(metadataRefresh: Double = 30, youngProcessAge: Double = 60, markerRefresh: Double = 60)
    }
    private struct Counter { var value: UInt64; var time: Double }
    /// A start time and Mach start recorded from a fully verified read, used to skip the next identity re-read.
    private struct VerifiedStart { var uid: UInt32; var seconds: UInt64; var micros: UInt64; var abstime: UInt64 }
    private struct Metadata {
        var name: String; var executable: String; var workingDirectory: String?; var project: String?
        var application: (String, String, String); var runtime: String?
        var endpoints: [Endpoint]; var portAvailability: Availability; var refreshed: Double
        /// rusage's executable image UUID from the read that produced this metadata; (0, 0) when unknown.
        var imageHigh: UInt64 = 0; var imageLow: UInt64 = 0
    }
    private let mode: CollectionMode
    private var metadata: [ProcessKey: Metadata] = [:]
    private var projectCache: (epoch: Double, byCWD: [String: String], markers: [String: Bool])?
    private var processCounters: [ProcessKey: Counter] = [:]
    private var verifiedStarts: [Int32: VerifiedStart] = [:]
    /// Reused every sample instead of allocating and zeroing 256 KiB.
    private var pidBuffer = [Int32](repeating: 0, count: 65536)
    private var interfaceCounters: [String: (UInt64, UInt64, Double)] = [:]
    private var systemCounter: AmidSystem?
    private var powerSampleTime: Double?
    private var cachedBattery: BatterySnapshot?
    private var cachedThermal = "Unknown"
    private var firstSeen: [ProcessKey: Date] = [:]
    private var stringStorage = ProcessStringStorage()
    private var bootID: String?
    private var pressureObserver: MemoryPressureObserver?
    public init(mode: CollectionMode = .full) { self.mode = mode }
    var retainedStringIdentityCount: Int { stringStorage.retainedIdentityCount }
    var initializedCollectionResources: Bool { bootID != nil || pressureObserver != nil }
    private func initializeCollectionResources() {
        guard bootID == nil else { return }
        var buffer = [CChar](repeating: 0, count: 128)
        let result = amid_boot(&buffer, Int32(buffer.count))
        bootID = result == 0 ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "unavailable-\(UUID().uuidString)"
        pressureObserver = MemoryPressureObserver()
    }
    public func resetBaselines() { pressureObserver?.reset(); stringStorage.reset(); processCounters.removeAll(); verifiedStarts.removeAll(); firstSeen.removeAll(); interfaceCounters.removeAll(); systemCounter = nil; powerSampleTime = nil; metadata.removeAll(); projectCache = nil }
    /// Verification-only synchronous own-current-thread attribution; sampling behavior is unchanged.
    public func profiledSample(cadence: Double = 5, projectBoundaries: [String] = []) -> (snapshot: Snapshot, measurement: OwnCurrentThreadMeasurement.Report, breakdown: SamplerProfile.Report) {
        let measurement = OwnCurrentThreadMeasurement()
        let profile = SamplerProfile(measurement: measurement)
        let snapshot = sample(cadence: cadence, projectBoundaries: projectBoundaries, profile: profile)
        return (snapshot, measurement.report(), profile.finish())
    }
    public func sample(cadence: Double = 5, projectBoundaries: [String] = []) -> Snapshot {
        sample(cadence: cadence, projectBoundaries: projectBoundaries, profile: nil)
    }
    private func sample(cadence: Double, projectBoundaries: [String], profile: SamplerProfile?) -> Snapshot {
        profile?.begin(.enumeration)
        let start = ProcessInfo.processInfo.systemUptime
        let date = Date()
        initializeCollectionResources()
        guard let bootID else { profile?.end(.enumeration); stringStorage.reset(); return Snapshot(timestamp: date, cadence: cadence, expectedCadence: cadence, availability: .unavailable) }
        let count = amid_pids(&pidBuffer, Int32(pidBuffer.count))
        let pids = pidBuffer
        profile?.end(.enumeration)
        guard count >= 0 else { stringStorage.reset(); return Snapshot(timestamp: date, cadence: cadence, expectedCadence: cadence, availability: .denied, notes: ["Process enumeration unavailable"]) }
        var processes: [ProcessSample] = []
        var inaccessible = 0
        var projectsByCWD: [String: String] = [:]
        var markerCache: [String: Bool] = [:]
        var policy: (metadataRefresh: Double, youngProcessAge: Double)?
        if case let .incremental(metadataRefresh, youngProcessAge, markerRefresh) = mode {
            policy = (metadataRefresh, youngProcessAge)
            // Project markers can appear or disappear; incremental caches expire as a whole.
            if let cache = projectCache, start - cache.epoch < markerRefresh { projectsByCWD = cache.byCWD; markerCache = cache.markers }
            else { projectCache = (start, [:], [:]) }
        }
        var nextMetadata: [ProcessKey: Metadata] = [:]
        var nextCounters: [ProcessKey: Counter] = [:]
        var nextSeen: [ProcessKey: Date] = [:]
        var nextVerified: [Int32: VerifiedStart] = [:]
        let expected = min(Int(count), pids.count)
        processes.reserveCapacity(expected); nextCounters.reserveCapacity(expected); nextSeen.reserveCapacity(expected); nextVerified.reserveCapacity(expected)
        if policy != nil { nextMetadata.reserveCapacity(expected) }
        var ports = [AmidPort](repeating: AmidPort(), count: 256)
        profile?.begin(.processLoop)
        for pid in pids.prefix(min(Int(count), pids.count)) where pid > 0 {
            profile?.beginIteration()
            defer { profile?.endIteration() }
            var refreshCounters: AmidCounters?
            var refreshVerified: VerifiedStart?
            if let policy {
                var counters = AmidCounters()
                let expectation = verifiedStarts[pid]
                let counterStatus = amid_counters_expect(pid, expectation?.uid ?? 0, expectation?.seconds ?? 0, expectation?.micros ?? 0, expectation?.abstime ?? 0, &counters)
                profile?.endFine(.processOS)
                guard counterStatus == 1 else { inaccessible += 1; continue }
                // Recorded only once this sample is accepted (cached here, or after the metadata and identity checks below).
                let verified = counters.start_abstime != 0 ? VerifiedStart(uid: counters.uid, seconds: counters.seconds, micros: counters.micros, abstime: counters.start_abstime) : nil
                let identity = ProcessIdentity(bootID: bootID, pid: pid, uid: counters.uid, startSeconds: counters.seconds, startMicroseconds: counters.micros)
                let key = ProcessKey(identity)
                let cachedMetadata = metadata[key]
                // Byte-identical kernel name: reuse the cached String instead of decoding a new one.
                let name = cachedMetadata.flatMap { cStringHasBytes(&counters.name, of: $0.name) ? $0.name : nil } ?? cString(counters.name)
                let seen = firstSeen[key] ?? date
                // A changed name or executable image (rusage's Mach-O UUID, replaced by exec) means new metadata; new, young
                // and stale processes also get a full metadata read.
                if let cached = cachedMetadata, cached.name == name, cached.imageHigh == counters.image_hi, cached.imageLow == counters.image_lo,
                   start - cached.refreshed < policy.metadataRefresh,
                   date.timeIntervalSince1970 - Double(counters.seconds) >= policy.youngProcessAge {
                    var cpu: Double?
                    if counters.cpu_known == 1 {
                        if let prior = processCounters[key], counters.cpu >= prior.value, start > prior.time { cpu = Double(counters.cpu - prior.value) / (start - prior.time) / 1_000_000_000 * 100 }
                        nextCounters[key] = Counter(value: counters.cpu, time: start)
                    }
                    profile?.endFine(.decoding)
                    nextMetadata[key] = cached
                    nextSeen[key] = seen
                    if let verified { nextVerified[pid] = verified }
                    processes.append(ProcessSample(identity: identity, parentPID: counters.parent, executable: cached.executable, name: name, runtime: cached.runtime, cpuPercent: cpu, memoryBytes: counters.memory_method == 0 ? nil : counters.memory, memoryMethod: counters.memory_method == 1 ? .footprint : counters.memory_method == 2 ? .rss : .unavailable, workingDirectory: cached.workingDirectory, projectPath: cached.project, applicationID: cached.application.0, applicationName: cached.application.1, groupingReason: cached.application.2, endpoints: cached.endpoints, portAvailability: cached.portAvailability, observedSince: seen))
                    profile?.endFine(.construction)
                    continue
                }
                refreshCounters = counters
                refreshVerified = verified
            }
            var raw = AmidProcess()
            let processStatus: Int32
            if let counters = refreshCounters {
                // The counters were just read and verified; fetch only path and working directory for that identity.
                raw.pid = pid; raw.parent = counters.parent; raw.uid = counters.uid; raw.seconds = counters.seconds; raw.micros = counters.micros
                raw.cpu = counters.cpu; raw.memory = counters.memory; raw.cpu_known = counters.cpu_known; raw.memory_method = counters.memory_method
                raw.name = counters.name
                processStatus = amid_metadata(pid, counters.uid, counters.seconds, counters.micros, &raw)
            } else { processStatus = amid_process(pid, &raw) }
            profile?.endFine(.processOS)
            guard processStatus == 1 else { inaccessible += 1; continue }
            let identity = ProcessIdentity(bootID: bootID, pid: pid, uid: raw.uid, startSeconds: raw.seconds, startMicroseconds: raw.micros)
            let key = ProcessKey(identity)
            var cpu: Double?
            if raw.cpu_known == 1 {
                if let prior = processCounters[key], raw.cpu >= prior.value, start > prior.time { cpu = Double(raw.cpu - prior.value) / (start - prior.time) / 1_000_000_000 * 100 }
                nextCounters[key] = Counter(value: raw.cpu, time: start)
            }
            let executable = cString(raw.executable)
            let name = cString(raw.name)
            let observedCWD = raw.cwd_status == 1 ? cString(raw.cwd) : ""
            let cwd = observedCWD.isEmpty ? nil : observedCWD
            profile?.endFine(.decoding)
            // Both labels are pure functions of executable, identity and name: reuse them when a refresh finds the same bytes.
            let app: (String, String, String), runtime: String?
            if let cached = metadata[key], ProcessStringStorage.sameBytes(cached.executable, executable), ProcessStringStorage.sameBytes(cached.name, name) {
                app = cached.application; runtime = cached.runtime
            } else { app = Self.application(executable: executable, identity: identity, name: name); runtime = Self.runtime(executable) }
            profile?.endFine(.application)
            var project: String?
            if let cwd {
                if let cached = projectsByCWD[cwd] { profile?.count(.cwdCacheHit); project = cached.isEmpty ? nil : cached }
                else { profile?.count(.cwdCacheMiss); project = ProjectAttribution.root(for: cwd, boundaries: projectBoundaries, markerCache: &markerCache, profile: profile); projectsByCWD[cwd] = project ?? "" }
            }
            profile?.endFine(.project)
            var portStatus: Int32 = 0
            let portCount = amid_ports(pid, &ports, Int32(ports.count), &portStatus)
            // Revalidate identity after socket inspection as well.
            let identityMatches = amid_identity_matches(pid, raw.uid, raw.seconds, raw.micros)
            profile?.endFine(.portsValidation)
            guard identityMatches == 1 else { inaccessible += 1; continue }
            let endpoints = Set(ports.prefix(Int(portCount)).map { item in
                let address = cString(item.address)
                return Endpoint(address: address, port: item.port, family: item.family == AF_INET ? "IPv4" : "IPv6", scope: address.hasPrefix("127.") || address == "::1" ? "Loopback" : address == "0.0.0.0" || address == "::" ? "All interfaces" : "Interface")
            }).sorted { $0.id < $1.id }
            let seen = firstSeen[key] ?? date
            nextSeen[key] = seen
            if let refreshVerified { nextVerified[pid] = refreshVerified }
            let portAvailability: Availability = portStatus == 1 ? .available : portStatus == 2 ? .denied : .unavailable
            if let policy {
                // First reads are backdated by a per-process fraction so cached processes do not all refresh together.
                let refreshed = metadata[key] == nil ? start - Self.refreshStagger(pid: pid, interval: policy.metadataRefresh) : start
                nextMetadata[key] = Metadata(name: name, executable: executable, workingDirectory: cwd, project: project, application: app,
                                                  runtime: runtime, endpoints: endpoints, portAvailability: portAvailability, refreshed: refreshed,
                                                  imageHigh: refreshCounters?.image_hi ?? 0, imageLow: refreshCounters?.image_lo ?? 0)
            }
            processes.append(ProcessSample(identity: identity, parentPID: raw.parent, executable: executable, name: name, runtime: runtime, cpuPercent: cpu, memoryBytes: raw.memory_method == 0 ? nil : raw.memory, memoryMethod: raw.memory_method == 1 ? .footprint : raw.memory_method == 2 ? .rss : .unavailable, workingDirectory: cwd, projectPath: project, applicationID: app.0, applicationName: app.1, groupingReason: app.2, endpoints: endpoints, portAvailability: portAvailability, observedSince: seen))
            profile?.endFine(.construction)
        }
        profile?.end(.processLoop)
        if policy != nil {
            metadata = nextMetadata
            if let epoch = projectCache?.epoch { projectCache = (epoch, projectsByCWD, markerCache) }
        }
        profile?.begin(.stringReuse)
        stringStorage.reuseStorage(in: &processes)
        processCounters = nextCounters; firstSeen = nextSeen
        if policy != nil { verifiedStarts = nextVerified }
        profile?.end(.stringReuse)
        let system = collectSystem(time: start, profile: profile)
        return Snapshot(timestamp: date, system: system, processes: processes, enumeratedCount: Int(count), inaccessibleCount: inaccessible, duration: ProcessInfo.processInfo.systemUptime - start, cadence: cadence, expectedCadence: cadence, availability: .available, notes: ["CPU is percent of one logical core; first samples and reset counters are unknown.", "Project attribution uses explicit containing roots or marker existence within twelve ancestors.", "Application grouping uses outer bundle path or exact executable path; ancestry is not inferred."])
    }
    /// Below one full interval, so a backdated first read is never immediately due again.
    static func refreshStagger(pid: Int32, interval: Double) -> Double {
        interval * Double(UInt32(bitPattern: pid) % 997) / 997
    }
    public static func application(executable: String, identity: ProcessIdentity, name: String) -> (String, String, String) {
        let components = executable.split(separator: "/")
        // A Simulator runtime is one outer bundle: its apps and daemons group together, not as Mac apps. The runtime is
        // mounted at a per-boot random path, so the group is keyed by the runtime bundle's name to stay stable.
        if let index = components.firstIndex(where: { $0.hasSuffix(".simruntime") }) {
            return ("simruntime:\(components[index])", String(components[index].dropLast(11)) + " Simulator", "Executable inside a Simulator runtime bundle (\(components[index])); its mount path varies by boot")
        }
        guard !executable.isEmpty else { return ("process:\(identity.id)", name, "Executable unavailable; individual process identity") }
        let bundle = components.firstIndex { $0.hasSuffix(".app") }
        let path = bundle.map { Array(components[...$0]) } ?? components
        let observed = bundle == nil ? "executable:\(executable)" : "bundle:/" + path.joined(separator: "/")
        let title = bundle.map { String(components[$0].dropLast(4)) } ?? executableDisplayName(components)
        let id = ApplicationIdentity.canonical(observed)
        // Every installed version of one tool shares a group; the version stays visible per process.
        if id != observed, let version = ApplicationIdentity.version(in: path, executable: bundle == nil) {
            return (id, title, "Version \(version.text) of this tool; all of its installed versions share one group")
        }
        return (id, title, bundle == nil ? "Exact executable path; no parent inference" : "Executable inside outer application bundle")
    }
    /// A version-numbered executable (…/claude/versions/2.1.332) is named after its tool: "claude".
    static func executableDisplayName(_ components: [Substring]) -> String {
        guard let last = components.last else { return "" }
        guard components.count >= 3, components[components.count - 2] == "versions", ApplicationIdentity.isVersion(last) else { return String(last) }
        return String(components[components.count - 3])
    }
    /// kern.memorystatus_vm_pressure_level values; anything else is not a reading.
    static func pressure(level: Int32) -> Pressure? {
        switch level { case 1: .normal; case 2: .warning; case 4: .critical; default: nil }
    }
    public static func runtime(_ executable: String) -> String? {
        let name = executable.split(separator: "/").last.map { String($0).lowercased() } ?? ""
        if name == "node" { return "Node.js" }
        // Claude Code's native installer keeps each release as …/claude/versions/<numeric version>, exactly.
        let parts = executable.split(separator: "/")
        if parts.count >= 3, parts[parts.count - 2] == "versions", parts[parts.count - 3] == "claude",
           let version = parts.last, version.first?.isNumber == true, version.contains("."),
           version.allSatisfy({ $0.isNumber || $0 == "." }) { return "Claude Code CLI" }
        if name == "codex" { return "Codex CLI" }
        if name == "claude" { return "Claude Code CLI" }
        if name == "gemini" { return "Gemini CLI" }
        if name == "ollama" { return "Ollama" }
        let pythonVersion = name.hasPrefix("python3.") && !name.dropFirst(8).isEmpty &&
            name.dropFirst(8).split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
            }
        if name == "python" || name == "python3" || pythonVersion { return "Python" }
        if name == "swift" || name == "swift-frontend" { return "Swift" }
        return nil
    }
    enum VolumeRead { case notLocal, unavailable, volume(VolumeSnapshot) }
    static func volumeCollection(urls: [URL]?, read: (URL) -> VolumeRead) -> ([VolumeSnapshot], CollectionStatus) {
        guard let urls else { return ([], .unavailable) }
        var rows: [VolumeSnapshot] = []; var failed = false
        for url in urls {
            switch read(url) {
            case .notLocal: break
            case .unavailable: failed = true
            case .volume(let row):
                rows.append(row)
                if row.capacity == nil || row.available == nil { failed = true }
            }
        }
        return (rows, failed ? (rows.isEmpty ? .unavailable : .partial) : .complete)
    }
    func collectInterfaces(time: Double, read: @Sendable (inout [AmidInterface]) -> Int32) -> ([InterfaceSnapshot], CollectionStatus) {
        var interfaces = [AmidInterface](repeating: AmidInterface(), count: 256)
        let count = read(&interfaces); var next: [String: (UInt64, UInt64, Double)] = [:]
        if count < 0 || count > Int32(interfaces.count) { interfaceCounters.removeAll(); return ([], .unavailable) }
        var output: [InterfaceSnapshot] = []
        if count > 0 { output = interfaces.prefix(Int(count)).map { item in
            let name = cString(item.name); var received: Double?; var sent: Double?
            if let prior = interfaceCounters[name], time > prior.2, item.received >= prior.0, item.sent >= prior.1 { received = Double(item.received - prior.0) / (time - prior.2); sent = Double(item.sent - prior.1) / (time - prior.2) }
            next[name] = (item.received, item.sent, time)
            return InterfaceSnapshot(id: name, receivedBytesPerSecond: received, sentBytesPerSecond: sent, isVirtual: !name.hasPrefix("en"))
        } }
        interfaceCounters = next
        return (output, .complete)
    }
    static func internalBatterySnapshot(_ description: [String: Any]) -> BatterySnapshot {
        let current = description[kIOPSCurrentCapacityKey] as? Double
        let maximum = description[kIOPSMaxCapacityKey] as? Double
        let onBattery: Bool?
        switch description[kIOPSPowerSourceStateKey] as? String {
        case kIOPSBatteryPowerValue: onBattery = true
        case kIOPSACPowerValue: onBattery = false
        default: onBattery = nil
        }
        // Foundation can bridge numeric NSNumber values to Bool; IOPS requires CFBoolean.
        let isCharging = description[kIOPSIsChargingKey].flatMap { value in
            CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() ? value as? Bool : nil
        }
        return BatterySnapshot(percent: current.flatMap { c in maximum.flatMap { $0 > 0 ? c / $0 * 100 : nil } }, isCharging: isCharging, onBattery: onBattery, condition: description[kIOPSBatteryHealthConditionKey] as? String ?? description[kIOPSBatteryHealthKey] as? String ?? "Condition unavailable")
    }
    private func collectSystem(time: Double, profile: SamplerProfile?) -> SystemSnapshot {
        profile?.begin(.systemCounters)
        var result = SystemSnapshot(); var raw = AmidSystem(); amid_system(&raw)
        if raw.cpu_known == 1, let prior = systemCounter {
            let nowTotal = raw.user + raw.system + raw.idle + raw.nice
            let oldTotal = prior.user + prior.system + prior.idle + prior.nice
            if nowTotal > oldTotal, raw.idle >= prior.idle, raw.user >= prior.user, raw.system >= prior.system, raw.nice >= prior.nice { result.cpuPercent = 100 * (1 - Double(raw.idle - prior.idle) / Double(nowTotal - oldTotal)) }
        }
        systemCounter = raw.cpu_known == 1 ? raw : nil
        var load = [Double](repeating: 0, count: 3); let n = getloadavg(&load, 3); result.loadAverage = n > 0 ? Array(load.prefix(Int(n))) : []
        result.memory.physical = ProcessInfo.processInfo.physicalMemory
        if raw.memory_known == 1 {
            result.memory.active = raw.active; result.memory.inactive = raw.inactive; result.memory.wired = raw.wired; result.memory.compressed = raw.compressed; result.memory.free = raw.free
            if raw.app_memory_known == 1 {
                // VM counters are not read atomically; purgeable can briefly exceed anonymous pages.
                result.memory.appMemory = raw.internal_bytes - min(raw.purgeable, raw.internal_bytes)
                result.memory.cachedFiles = raw.external.addingReportingOverflow(raw.purgeable).overflow ? nil : raw.external + raw.purgeable
            }
        }
        result.memory.swapUsed = raw.swap_known == 1 ? raw.swap : nil
        result.memory.pressure = Self.pressure(level: raw.pressure) ?? pressureObserver?.current() ?? .unknown
        profile?.end(.systemCounters)
        profile?.begin(.volumes)
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        let volumeResult = Self.volumeCollection(urls: FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes])) { url in
            guard let v = try? url.resourceValues(forKeys: keys), let local = v.volumeIsLocal else { return .unavailable }
            guard local else { return .notLocal }
            return .volume(VolumeSnapshot(id: url.path, name: v.volumeName ?? url.lastPathComponent, capacity: v.volumeTotalCapacity.map { UInt64(max(0, $0)) }, available: v.volumeAvailableCapacity.map { UInt64(max(0, $0)) }, isStartup: url.path == "/", definition: "Volume available capacity; shared APFS capacity can overlap"))
        }
        result.volumes = volumeResult.0; result.volumeCollectionStatus = volumeResult.1
        profile?.end(.volumes)
        profile?.begin(.interfaces)
        let interfaceResult = collectInterfaces(time: time) { amid_interfaces(&$0, 256) }
        result.interfaces = interfaceResult.0; result.interfaceCollectionStatus = interfaceResult.1
        profile?.end(.interfaces)
        profile?.begin(.power)
        defer { profile?.end(.power) }
        if let last = powerSampleTime, time - last < 10 {
            result.battery = cachedBattery; result.thermalState = cachedThermal; return result
        }
        switch ProcessInfo.processInfo.thermalState { case .nominal: result.thermalState = "Nominal"; case .fair: result.thermalState = "Fair"; case .serious: result.thermalState = "Serious"; case .critical: result.thermalState = "Critical"; @unknown default: result.thermalState = "Unknown" }
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for source in sources {
                guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any], d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                result.battery = Self.internalBatterySnapshot(d)
                break
            }
        }
        cachedBattery = result.battery; cachedThermal = result.thermalState; powerSampleTime = time
        return result
    }
}

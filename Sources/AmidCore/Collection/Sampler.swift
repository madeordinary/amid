import Foundation
import Darwin
import IOKit.ps
import CAmid

private func cString<T>(_ value: T) -> String {
    var copy = value
    return withUnsafePointer(to: &copy) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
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
    /// A process that has used no CPU cannot have changed its own folder or ports, so its metadata is kept past the normal
    /// refresh. Others can still rename its folder or add a project marker, so it is read again after `idleRefresh`.
    public enum CollectionMode: Sendable, Equatable {
        case full
        case incremental(metadataRefresh: Double = 30, youngProcessAge: Double = 60, markerRefresh: Double = 60, idleRefresh: Double = 300)
    }
    /// What a refresh learned about one process, reused until the next one.
    private struct Metadata {
        /// The accepted sample; every later one is a copy with new CPU, memory and parent.
        var sample: ProcessSample
        var refreshed: Double
        /// CPU total read just before this metadata. While it has not grown the process has not run.
        var cpu: UInt64?
        /// rusage's executable image UUID and the short name from the read that produced this metadata; 0 when unknown.
        var imageHigh: UInt64 = 0, imageLow: UInt64 = 0, commHigh: UInt64 = 0, commLow: UInt64 = 0
    }
    private final class Tracked: ChildCPUAccount {
        let key: ProcessKey
        let seen: Date
        var cpu: (value: UInt64, time: Double)?
        /// Mach start recorded from a fully verified read, used to skip the next identity re-read; 0 when unknown.
        var abstime: UInt64 = 0
        var metadata: Metadata?
        var pass: UInt64 = 0
        var parent: Int32 = 0
        var children: UInt64 = 0, childrenRead: UInt64 = 0
        var childrenUnknown = false, ignoresChildren = false, zombie = false
        init(key: ProcessKey, seen: Date) { self.key = key; self.seen = seen }
        var ended: FinishedChildren.Ended { ended(ownCPU: cpu?.value) }
        /// CPU since the previous read, then remembers this one.
        func percent(_ value: UInt64, at time: Double) -> Double? {
            defer { cpu = (value, time) }
            guard let cpu, value >= cpu.value, time > cpu.time else { return nil }
            return Double(value - cpu.value) / (time - cpu.time) / 1_000_000_000 * 100
        }
    }
    private let mode: CollectionMode
    private var projectCache: (epoch: Double, byCWD: [String: String], markers: [String: Bool])?
    private var tracked: [Int32: Tracked] = [:]
    private var pass: UInt64 = 0
    /// Start of the previous incremental sample, on both clocks; nil when there is none to compare with.
    private var previousSample: (uptime: Double, abstime: UInt64)?
    /// Processes that can't be read (other users'), except those started by launchd: whoever started them collects their CPU.
    private var unreadable: [Int32: (key: ProcessKey, parent: Int32)] = [:]
    private let table = ProcessTable()
    /// Reused every sample instead of allocating and zeroing 256 KiB.
    private var pidBuffer = [Int32](repeating: 0, count: 65536)
    private var interfaceCounters: [String: (UInt64, UInt64, Double)] = [:]
    private var systemCounter: AmidSystem?
    private var powerSampleTime: Double?
    private var cachedBattery: BatterySnapshot?
    private var cachedThermal = "Unknown"
    private var bootID: String?
    private var pressureObserver: MemoryPressureObserver?
    public init(mode: CollectionMode = .full) { self.mode = mode }
    var trackedProcessCount: Int { tracked.count }
    func failNextProcessListForTesting() { table.failsOnceForTesting = true }
    var initializedCollectionResources: Bool { bootID != nil || pressureObserver != nil }
    private func initializeCollectionResources() {
        guard bootID == nil else { return }
        var buffer = [CChar](repeating: 0, count: 128)
        let result = amid_boot(&buffer, Int32(buffer.count))
        bootID = result == 0 ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "unavailable-\(UUID().uuidString)"
        pressureObserver = MemoryPressureObserver()
    }
    public func resetBaselines() { pressureObserver?.reset(); tracked.removeAll(); unreadable.removeAll(); previousSample = nil; interfaceCounters.removeAll(); systemCounter = nil; powerSampleTime = nil; projectCache = nil }
    /// The next sample reads every process's folder, project and ports again. CPU is still measured since the last one.
    public func rereadDetails() { projectCache = nil; for entry in tracked.values { entry.metadata?.refreshed = -.infinity } }
    /// Verification-only synchronous own-current-thread attribution; sampling behavior is unchanged.
    public func profiledSample(cadence: Double = 5, projectBoundaries: [String] = [], followingFolders: Bool = false) -> (snapshot: Snapshot, measurement: OwnCurrentThreadMeasurement.Report, breakdown: SamplerProfile.Report) {
        let measurement = OwnCurrentThreadMeasurement()
        let profile = SamplerProfile(measurement: measurement)
        let snapshot = sample(cadence: cadence, projectBoundaries: projectBoundaries, followingFolders: followingFolders, profile: profile)
        return (snapshot, measurement.report(), profile.finish())
    }
    /// `followingFolders` notices at once when a process moves to another folder, not at its next refresh: while a project is
    /// excluded, nothing measured inside it may be saved under the project the process came from.
    public func sample(cadence: Double = 5, projectBoundaries: [String] = [], followingFolders: Bool = false) -> Snapshot {
        sample(cadence: cadence, projectBoundaries: projectBoundaries, followingFolders: followingFolders, profile: nil)
    }
    private func sample(cadence: Double, projectBoundaries: [String], followingFolders: Bool, profile: SamplerProfile?) -> Snapshot {
        profile?.begin(.enumeration)
        let start = ProcessInfo.processInfo.systemUptime
        let date = Date(), steady = ClockWatch.Reading.now().steady
        initializeCollectionResources()
        guard let bootID else { profile?.end(.enumeration); return Snapshot(timestamp: date, cadence: cadence, expectedCadence: cadence, availability: .unavailable) }
        var policy: (metadataRefresh: Double, youngProcessAge: Double, idleRefresh: Double)?
        if case let .incremental(metadataRefresh, youngProcessAge, _, idleRefresh) = mode { policy = (metadataRefresh, youngProcessAge, idleRefresh) }
        // Incremental mode takes every identity from one call; without it, each process is read on its own as in full mode.
        let rows = policy == nil ? nil : table.read()
        let count = rows?.count ?? Int(amid_pids(&pidBuffer, Int32(pidBuffer.count)))
        profile?.end(.enumeration)
        guard count >= 0 else { return Snapshot(timestamp: date, cadence: cadence, expectedCadence: cadence, availability: .denied, notes: ["Process enumeration unavailable"]) }
        var processes: [ProcessSample] = []
        var inaccessible = 0
        var projectsByCWD: [String: String] = [:]
        var markerCache: [String: Bool] = [:]
        if case let .incremental(_, _, markerRefresh, _) = mode {
            // Project markers can appear or disappear; incremental caches expire as a whole.
            if let cache = projectCache, start - cache.epoch < markerRefresh { projectsByCWD = cache.byCWD; markerCache = cache.markers }
            else { projectCache = (start, [:], [:]) }
        }
        let expected = rows?.count ?? min(count, pidBuffer.count)
        processes.reserveCapacity(expected)
        pass &+= 1
        let previous = previousSample, abstime = amid_now()
        previousSample = rows == nil ? nil : (start, abstime)
        var ended: [Int32: FinishedChildren.Ended] = [:], stillUnreadable: [Int32: (key: ProcessKey, parent: Int32)] = [:]
        let caller = geteuid()
        var ownUnread = Set<ProcessIdentity>()
        func unread(_ row: AmidRow?) {
            inaccessible += 1
            if let row, row.uid == caller { ownUnread.insert(ProcessIdentity(bootID: bootID, pid: row.pid, uid: row.uid, startSeconds: row.seconds, startMicroseconds: row.micros)) }
            if let row, row.parent > 1 { stillUnreadable[row.pid] = (ProcessKey(row), row.parent) }
        }
        /// It has ended, before or during this sample. Its parent has its CPU only once it collects it, perhaps samples later.
        func finished(_ row: AmidRow?) {
            guard let row, unreadable[row.pid]?.key != ProcessKey(row) else { unread(row); return }
            let entry = tracked[row.pid] ?? Tracked(key: ProcessKey(row), seen: date)
            // One that began since the last sample was never shown, so nothing is taken off its parent's total. Without a last
            // sample nobody knows, and `FinishedChildren.restart` says so.
            if tracked[row.pid] == nil { entry.cpu = (0, start) }
            if row.no_wait != 0 { entry.ignoresChildren = true }
            entry.parent = row.parent; entry.zombie = true; entry.pass = pass; tracked[row.pid] = entry; inaccessible += 1
        }
        var ports = [AmidPort](repeating: AmidPort(), count: 256)
        profile?.begin(.processLoop)
        for index in 0..<expected {
            let row = rows?[index]
            let pid = row?.pid ?? pidBuffer[index]
            guard pid > 0 else { continue }
            profile?.beginIteration()
            defer { profile?.endIteration() }
            // macOS refuses every read below for another user's process.
            if let row, caller != 0, row.uid != caller { unread(row); continue }
            let prior = tracked[pid]
            if let row, let prior, prior.key != ProcessKey(row) { ended[pid] = prior.ended; tracked[pid] = nil }
            if let row, row.zombie != 0 { finished(row); continue }
            // One read is enough for a process already verified (see amid_usage), still running the same executable.
            if let policy, let row, let prior, let known = prior.metadata, prior.key == ProcessKey(row), !prior.zombie,
               known.commHigh == row.comm_hi, known.commLow == row.comm_lo, known.imageHigh | known.imageLow != 0 {
                var usage = AmidUsage()
                let status = amid_usage(pid, caller, prior.abstime, &usage)
                profile?.endFine(.processOS)
                if status == 1, known.imageHigh == usage.image_hi, known.imageLow == usage.image_lo {
                    let age = start - known.refreshed
                    let due = age >= policy.metadataRefresh || date.timeIntervalSince1970 - Double(row.seconds) < policy.youngProcessAge
                    let still = usage.cpu == known.cpu
                    if (!due || (still && age < policy.idleRefresh)) && (still || !followingFolders || amid_in_folder(pid, known.sample.workingDirectory ?? "") == 1) {
                        var sample = known.sample
                        sample.parentPID = row.parent; sample.cpuPercent = prior.percent(usage.cpu, at: start)
                        sample.memoryBytes = usage.memory; sample.memoryMethod = .footprint
                        prior.pass = pass; prior.parent = row.parent; prior.childrenRead = usage.child_cpu; prior.ignoresChildren = row.no_wait != 0
                        processes.append(sample)
                        profile?.endFine(.construction)
                        continue
                    }
                }
            }
            var raw = AmidProcess()
            let processStatus: Int32
            var counters = AmidCounters()
            if policy != nil {
                let status = amid_counters(pid, &counters)
                guard status == 1 else { profile?.endFine(.processOS); if status == 3 { finished(row) } else { unread(row) }; continue }
                // The counters were just read and verified; fetch only path and working directory for that identity.
                raw.pid = pid; raw.parent = counters.parent; raw.uid = counters.uid; raw.seconds = counters.seconds; raw.micros = counters.micros
                raw.cpu = counters.cpu; raw.memory = counters.memory; raw.cpu_known = counters.cpu_known; raw.memory_method = counters.memory_method
                raw.name = counters.name
                processStatus = amid_metadata(pid, counters.uid, counters.seconds, counters.micros, &raw)
            } else { processStatus = amid_process(pid, &raw) }
            profile?.endFine(.processOS)
            guard processStatus == 1 else { if processStatus == 3 { finished(row) } else { unread(row) }; continue }
            let identity = ProcessIdentity(bootID: bootID, pid: pid, uid: raw.uid, startSeconds: raw.seconds, startMicroseconds: raw.micros)
            let key = ProcessKey(identity)
            // The listed process ended and another took its ID a moment later; the next sample lists that one.
            if let row, ProcessKey(row) != key { finished(row); continue }
            let entry = prior.flatMap { $0.key == key && !$0.zombie ? $0 : nil } ?? Tracked(key: key, seen: date)
            let executable = cString(raw.executable)
            let name = cString(raw.name)
            let observedCWD = raw.cwd_status == 1 ? cString(raw.cwd) : ""
            let cwd = observedCWD.isEmpty ? nil : observedCWD
            profile?.endFine(.decoding)
            // Both labels are pure functions of executable, identity and name: reuse them when a refresh finds the same bytes.
            let old = entry.metadata?.sample
            let app: (String, String, String), runtime: String?
            if let old, sameBytes(old.executable, executable), sameBytes(old.name, name) {
                app = (old.applicationID, old.applicationName, old.groupingReason); runtime = old.runtime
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
            guard identityMatches == 1 else { finished(row); continue }
            // Nothing is remembered as shown until the process is accepted.
            if entry.cpu == nil, let previous, counters.start_abstime > previous.abstime {
                // Started after the last sample, so all of its CPU belongs to this interval.
                entry.cpu = (0, previous.uptime)
            } else if entry.metadata == nil { entry.children = counters.child_cpu }
            entry.parent = raw.parent; entry.childrenRead = counters.child_cpu; entry.ignoresChildren = row.map { $0.no_wait != 0 } ?? false
            let cpu = raw.cpu_known == 1 ? entry.percent(raw.cpu, at: start) : nil
            if raw.cpu_known != 1 { entry.cpu = nil }
            let endpoints = Self.endpoints(ports.prefix(Int(portCount)))
            let portAvailability: Availability = portStatus == 1 ? .available : portStatus == 2 ? .denied : .unavailable
            var sample = ProcessSample(identity: identity, parentPID: raw.parent, executable: executable, name: name, runtime: runtime, cpuPercent: cpu, memoryBytes: raw.memory_method == 0 ? nil : raw.memory, memoryMethod: raw.memory_method == 1 ? .footprint : raw.memory_method == 2 ? .rss : .unavailable, workingDirectory: cwd, projectPath: project, applicationID: app.0, applicationName: app.1, groupingReason: app.2, endpoints: endpoints, portAvailability: portAvailability, observedSince: entry.seen, program: counters.image_hi == 0 ? nil : counters.image_hi)
            if let policy {
                if let old { sample.shareDetails(with: old) }
                // First reads are backdated by a per-process fraction so cached processes do not all refresh together.
                let refreshed = old == nil ? start - Self.refreshStagger(pid: pid, interval: policy.metadataRefresh) : start
                entry.abstime = counters.start_abstime
                entry.metadata = Metadata(sample: sample, refreshed: refreshed, cpu: raw.cpu_known == 1 ? raw.cpu : nil, imageHigh: counters.image_hi, imageLow: counters.image_lo,
                                          commHigh: row?.comm_hi ?? 0, commLow: row?.comm_lo ?? 0)
            }
            entry.pass = pass; tracked[pid] = entry
            processes.append(sample)
            profile?.endFine(.construction)
        }
        // Every accepted process has one entry; the rest have exited or could not be read.
        if tracked.count != processes.count {
            for (pid, entry) in tracked where entry.pass != pass { ended[pid] = entry.ended }
            tracked = tracked.filter { $0.value.pass == pass }
        }
        if rows != nil {
            for (pid, process) in unreadable where stillUnreadable[pid]?.key != process.key { ended[pid] = .init(parent: process.parent, counted: nil) }
            unreadable = stillUnreadable
        } else { unreadable.removeAll() }
        if rows != nil, let previous, start > previous.uptime { creditFinishedChildren(to: &processes, ended: ended, interval: start - previous.uptime) }
        else { FinishedChildren.restart(tracked) }
        profile?.end(.processLoop)
        if policy != nil, let epoch = projectCache?.epoch { projectCache = (epoch, projectsByCWD, markerCache) }
        let system = collectSystem(time: start, profile: profile)
        var snapshot = Snapshot(timestamp: date, system: system, processes: processes, enumeratedCount: count, inaccessibleCount: inaccessible, duration: ProcessInfo.processInfo.systemUptime - start, cadence: cadence, expectedCadence: cadence, availability: .available, notes: ["CPU is percent of one logical core; first samples and reset counters are unknown.", "Project attribution uses explicit containing roots or marker existence within twelve ancestors.", "Application grouping uses outer bundle path or exact executable path; ancestry is not inferred."])
        snapshot.steadyTime = steady
        if !ownUnread.isEmpty { snapshot.unread = ownUnread }
        if !stillUnreadable.isEmpty { snapshot.unreadParents = stillUnreadable.mapValues(\.parent) }
        return snapshot
    }
    private func creditFinishedChildren(to processes: inout [ProcessSample], ended: [Int32: FinishedChildren.Ended], interval: Double) {
        let limit = UInt64(interval * 1_000_000_000) * UInt64(ProcessInfo.processInfo.processorCount)
        let credit = FinishedChildren.settle(tracked, ended: ended, limit: limit) { pid, entry in amid_present(pid, entry.key.uid, entry.key.seconds, entry.key.micros) != 1 }
        guard !credit.isEmpty else { return }
        for index in processes.indices {
            guard let nanoseconds = credit[processes[index].identity.pid], nanoseconds > 0, let own = processes[index].cpuPercent else { continue }
            processes[index].cpuPercent = own + Double(nanoseconds) / interval / 10_000_000
        }
    }
    private static func endpoints(_ ports: ArraySlice<AmidPort>) -> [Endpoint] {
        guard !ports.isEmpty else { return [] }
        let unique = Set(ports.map { item in
            let address = cString(item.address)
            return Endpoint(address: address, port: item.port, family: item.family == AF_INET ? "IPv4" : "IPv6", scope: address.hasPrefix("127.") || address == "::1" ? "Loopback" : address == "0.0.0.0" || address == "::" ? "All interfaces" : "Interface")
        })
        return unique.sorted { $0.id < $1.id }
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
        // A desktop app may share its tool's name (Claude.app, Codex.app), so an app's main executable is not the tool. Claude
        // Code's own bundle, claude.app, is.
        let desktopApp = parts.count >= 4 && parts[parts.count - 2] == "MacOS" && parts[parts.count - 4].hasSuffix(".app") && parts[parts.count - 4] != "claude.app"
        if !desktopApp {
            if name == "codex" { return "Codex CLI" }
            if name == "claude" { return "Claude Code CLI" }
            if name == "gemini" { return "Gemini CLI" }
            if name == "agy" { return "Antigravity CLI" }
            if name == "copilot" { return "GitHub Copilot CLI" }
            if name == "opencode" { return "opencode" }
        }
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

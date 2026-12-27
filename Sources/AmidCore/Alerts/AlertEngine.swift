import Foundation

public enum AlertCategory: String, Codable, Sendable, CaseIterable {
    case memoryPressure, appCPU, appMemoryGrowth, swapGrowth, diskCapacity, lowActivityServer
    /// Its text names the largest memory holders, so an exclusion added later applies to it too.
    var namesMemoryHolders: Bool { self == .memoryPressure || self == .swapGrowth }
    public var title: String { switch self { case .memoryPressure: localized("Memory pressure"); case .appCPU: localized("Sustained CPU"); case .appMemoryGrowth: localized("Memory increased"); case .swapGrowth: localized("Swap increased"); case .diskCapacity: localized("Startup capacity"); case .lowActivityServer: localized("Low observed CPU") } }
}
public struct AlertSettings: Sendable, Equatable {
    public var enabledRules: Set<AlertCategory>
    public var excludedApplications: Set<String>
    public var excludedProjects: Set<String>
    public var diskThresholdBytes: UInt64
    /// How long history keeps an alert after its last change. One it has dropped must not come back as the same alert.
    public var lifetime: TimeInterval
    public init(enabledRules: Set<AlertCategory> = Set(AlertCategory.allCases), excludedApplications: Set<String> = [], excludedProjects: Set<String> = [], diskThresholdBytes: UInt64 = 10 * 1024 * 1024 * 1024, lifetime: TimeInterval = 2_592_000) { self.enabledRules = enabledRules; self.excludedApplications = excludedApplications; self.excludedProjects = excludedProjects; self.diskThresholdBytes = diskThresholdBytes; self.lifetime = lifetime }
}
/// Equatable lets @Observable skip reassigning unchanged alerts, so a sync does not invalidate the window every sample.
public struct AlertEvent: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var category: AlertCategory
    public var entityID: String
    /// Observed display name at the latest update (an app, project or listener); aliases are applied by the UI.
    public var entityName: String? = nil
    public var title: String
    public var detail: String
    public var startedAt: Date
    public var updatedAt: Date
    public var recoveredAt: Date?
    public var observationSuspended: Bool = false
    public var lastNotificationAt: Date? = nil
    public var dismissedAt: Date? = nil
    public var notificationEligible: Bool
}
public actor AlertEngine {
    private struct Point: Sendable { var time: Date; var value: Double; var method: MemoryMethod = .unavailable }
    /// CPU sampled at time t measures the interval ending at t, so each point after the first is weighted by the gap
    /// before it. The first point only opens the window; its value describes time before the window.
    /// `windowStart` clips the leading interval so an irregular cadence still averages exactly the rule's duration.
    private static func timeWeightedAverage(_ points: ArraySlice<Point>, windowStart: Date? = nil) -> Double? {
        guard points.count > 1, var previous = points.first else { return nil }
        var weighted = 0.0, elapsed = 0.0
        for point in points.dropFirst() {
            let from = max(previous.time, windowStart ?? previous.time)
            let dt = max(0, point.time.timeIntervalSince(from))
            weighted += point.value * dt; elapsed += dt
            previous = point
        }
        return elapsed > 0 ? weighted / elapsed : nil
    }
    /// Same style as the app's byte formatting, so alert amounts match Overview, Applications and the Settings threshold.
    private static func bytesText(_ value: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory) }
    private(set) var settings: AlertSettings
    /// A rule and the entity it watches; a struct key avoids building a string per entity per sample.
    private struct Key: Hashable, Sendable { let category: AlertCategory; let entity: String }
    /// `stamp` is the evaluation that last observed the window; unobserved windows are dropped after each evaluation.
    /// Points before `head` have left the window; they are compacted in bulk instead of shifting the array every sample.
    private struct Window: Sendable {
        var points: [Point] = []; var head = 0; var stamp: UInt64 = 0
        var active: ArraySlice<Point> { points[head...] }
    }
    private var windows: [Key:Window] = [:]
    private var evaluation: UInt64 = 0
    private var retained: [AlertEvent] = []
    /// `steady` is on the clock nobody can set, which goes on while Amid is paused or closed.
    private var lastNotification: [Key:(date: Date, steady: TimeInterval?)] = [:]
    private var lastSample: Date?
    private var normalSince: Date?
    /// Open events nobody is watching any more. Returns those that changed, so the Alerts screen can say so.
    @discardableResult private func suspend(_ category: AlertCategory? = nil, entity: String? = nil) -> [AlertEvent] {
        var changed: [AlertEvent] = []
        for i in retained.indices where retained[i].recoveredAt == nil && (category == nil || retained[i].category == category) && (entity == nil || retained[i].entityID == entity) {
            let known = retained[i].observationSuspended
            retained[i].observationSuspended = true; retained[i].notificationEligible = false
            if !known { changed.append(retained[i]) }
        }
        return changed
    }
    private var listenerSince: [String:Date] = [:]
    static let notificationGap: TimeInterval = 3600
    public init(settings: AlertSettings = .init()) { self.settings = settings }
    /// Starts again only what the change is about: a server watched for an hour stays watched when the disk limit changes.
    /// Returns the open alerts nobody watches until the next sample, or ever if their rule is now off.
    @discardableResult public func updateSettings(_ value: AlertSettings) -> [AlertEvent] {
        let old = settings; settings = value
        var affected = old.enabledRules.symmetricDifference(value.enabledRules)
        if old.diskThresholdBytes != value.diskThresholdBytes { affected.insert(.diskCapacity) }
        if old.excludedApplications != value.excludedApplications || old.excludedProjects != value.excludedProjects { affected.formUnion([.appCPU, .appMemoryGrowth, .lowActivityServer]) }
        windows = windows.filter { !affected.contains($0.key.category) }
        if affected.contains(.lowActivityServer) { listenerSince.removeAll() }
        return affected.flatMap { suspend($0) }
    }
    public func events() -> [AlertEvent] { retained }
    public func dismiss(_ id: UUID, at date: Date = Date()) -> AlertEvent? {
        guard let i = retained.firstIndex(where: { $0.id == id }) else { return nil }
        retained[i].dismissedAt = date; retained[i].updatedAt = date; retained[i].notificationEligible = false
        return retained[i]
    }
    @discardableResult public func suspendObservation() -> [AlertEvent] {
        windows.removeAll(); listenerSince.removeAll(); normalSince = nil; lastSample = nil
        return suspend()
    }
    private func isNotificationDue(_ key: Key, date: Date, steady: TimeInterval?) -> Bool {
        guard let last = lastNotification[key] else { return true }
        if let steady, let before = last.steady { return steady - before >= Self.notificationGap }
        return !(0..<Self.notificationGap).contains(date.timeIntervalSince(last.date))
    }
    var hasSampled: Bool { lastSample != nil }
    /// Tests show an alert that is being observed without the minutes of samples that open one.
    func watchForTesting(_ events: [AlertEvent]) { retained = events }
    /// `now` is the date as history trusts it, and `steady` the same moment on the clock nobody can set.
    @discardableResult public func restore(events: [AlertEvent], now: Date = Date(), steady: TimeInterval? = nil) -> [AlertEvent] {
        retained = events
        for event in events {
            let key = Key(category: event.category, entity: event.entityID)
            // One from a time still to come was sent under a wrong date, and says nothing.
            guard let date = event.lastNotificationAt, date <= now, date > (lastNotification[key]?.date ?? .distantPast) else { continue }
            lastNotification[key] = (date, steady.map { $0 - now.timeIntervalSince(date) })
        }
        return suspendObservation()
    }
    /// Drops events History no longer keeps after an exclusion change purged them, so a later observation opens a new event
    /// instead of reviving one whose identity and start predate the exclusion.
    public func forgetEvents(except kept: Set<UUID>) { retained.removeAll { !kept.contains($0.id) } }
    public func reset() { windows.removeAll(); listenerSince.removeAll(); retained.removeAll(); lastNotification.removeAll(); lastSample = nil; normalSince = nil }
    /// `applications` may carry `ResourceGroup.applications(snapshot)` already computed for this same snapshot. `lead` is how far
    /// history says the Mac's clock is ahead: an alert is forgotten here when history forgets it, not before.
    public func evaluate(_ snapshot: Snapshot, applications: [ResourceGroup]? = nil, sessions: [AgentSession] = [], lead: TimeInterval = 0) -> [AlertEvent] {
        let now = snapshot.timestamp
        if let lastSample, now == lastSample { return [] }
        // Too long since the last sample, or the clock was set back: either way the windows start again.
        let clockSetBack = lastSample.map { now < $0 } ?? false
        let discontinuity = clockSetBack || lastSample.map { now.timeIntervalSince($0) > max(30,(snapshot.expectedCadence ?? snapshot.cadence) * 2.5) } ?? false
        guard snapshot.availability == .available else { let stopped = suspendObservation(); lastSample = now; return stopped }
        var updates = discontinuity ? suspendObservation() : []
        self.lastSample = now
        let trusted = now.addingTimeInterval(-lead)
        retained.removeAll { trusted.timeIntervalSince($0.updatedAt) > settings.lifetime }
        evaluation &+= 1
        let stamp = evaluation
        // Keys with an open event. Almost every entity has none, so most observations skip scanning `retained`.
        var openKeys = Set<Key>()
        for event in retained where event.recoveredAt == nil { openKeys.insert(Key(category: event.category, entity: event.entityID)) }
        func observe(_ category: AlertCategory, _ entity: String, _ value: Double?, _ duration: Double, _ method: MemoryMethod = .unavailable, name: String? = nil, condition: (ArraySlice<Point>) -> Bool, recoveryCondition: ((ArraySlice<Point>) -> Bool)? = nil, detail: @autoclosure () -> String) {
            let key = Key(category: category, entity: entity)
            guard settings.enabledRules.contains(category), let value, value.isFinite else { windows.removeValue(forKey:key); if openKeys.contains(key) { updates += suspend(category,entity:entity) }; return }
            // Mutate the stored window in place (one lookup, no copy of the whole array).
            var methodChanged = false
            func advance(_ window: inout Window) -> ArraySlice<Point> {
                if let first = window.active.first, method != .unavailable && first.method != method { window.points = []; window.head = 0; methodChanged = true }
                window.points.append(Point(time:now,value:value,method:method))
                while window.points.count - window.head > 1 && now.timeIntervalSince(window.points[window.head + 1].time) >= duration { window.head += 1 }
                if window.head >= 32 && window.head * 2 >= window.points.count { window.points.removeFirst(window.head); window.head = 0 }
                window.stamp = stamp
                return window.active
            }
            let points = advance(&windows[key, default: Window()])
            if methodChanged && openKeys.contains(key) { updates += suspend(category,entity:entity) }
            let opened = points.first!.time
            let satisfied = now.timeIntervalSince(opened) >= duration && condition(points)
            if satisfied {
                if openKeys.contains(key), let index = retained.lastIndex(where: { $0.category == category && $0.entityID == entity && $0.recoveredAt == nil }) { retained[index].updatedAt = now; retained[index].detail = detail(); if let name { retained[index].entityName = name }; retained[index].observationSuspended = false; retained[index].notificationEligible = false; if retained[index].dismissedAt == nil { updates.append(retained[index]) } }
                else {
                    let eligible = category != .lowActivityServer && isNotificationDue(key, date: trusted, steady: snapshot.steadyTime)
                    if eligible { lastNotification[key] = (trusted, snapshot.steadyTime) }
                    // Averaged rules count evidence only from the clipped window start; the others include the opening point.
                    let evidenceStart = category == .appCPU || category == .lowActivityServer ? max(opened, now.addingTimeInterval(-duration)) : opened
                    var event = AlertEvent(id:UUID(),category:category,entityID:entity,title:category.title,detail:detail(),startedAt:evidenceStart,updatedAt:now,recoveredAt:nil,notificationEligible:eligible)
                    event.lastNotificationAt = lastNotification[key]?.date
                    event.entityName = name
                    retained.append(event); updates.append(event); openKeys.insert(key)
                }
            } else if category != .memoryPressure, openKeys.contains(key), (category == .diskCapacity || now.timeIntervalSince(opened) >= duration), let index = retained.lastIndex(where: { $0.category == category && $0.entityID == entity && $0.recoveredAt == nil }), (recoveryCondition?(points) ?? !condition(category == .diskCapacity ? ArraySlice([Point(time:now,value:value,method:method)]) : points)) { retained[index].observationSuspended = false; retained[index].recoveredAt = now; retained[index].updatedAt = now; retained[index].notificationEligible = false; updates.append(retained[index]) }
        }
        /// Names what is large, never what is to blame. Saved and sent as a notification, so exclusions apply.
        func holders() -> String {
            let largest = MemoryHolder.largest(3, applications: applications ?? ResourceGroup.applications(snapshot, sortedByMemory: false), sessions: sessions) { process in
                settings.excludedApplications.contains(process.applicationID) || (process.projectPath.map { settings.excludedProjects.contains($0) } ?? false)
            }
            guard !largest.isEmpty else { return "" }
            return " " + localizedFormat("Largest in memory: %@.", largest.map { $0.title + " " + ByteCountFormatter.string(fromByteCount: Int64(clamping: $0.memoryBytes), countStyle: .memory) }.joined(separator: ", "))
        }
        let pressure = snapshot.system.memory.pressure
        observe(.memoryPressure,"system", pressure == .unknown ? nil : (pressure == .normal ? 0 : 1),60,condition: { $0.allSatisfy { $0.value == 1 } },detail:localized("Warning or critical memory pressure sustained for 60 seconds.") + holders())
        if pressure == .normal, settings.enabledRules.contains(.memoryPressure) { if normalSince == nil { normalSince = now }; if now.timeIntervalSince(normalSince!) >= 300, let i = retained.lastIndex(where: { $0.category == .memoryPressure && $0.recoveredAt == nil }) { retained[i].observationSuspended = false; retained[i].recoveredAt = now; retained[i].updatedAt = now; retained[i].notificationEligible = false; updates.append(retained[i]) } } else { normalSince = nil }
        observe(.swapGrowth,"system", pressure == .warning || pressure == .critical ? snapshot.system.memory.swapUsed.map { Double($0) } : nil,900,condition: { ($0.last!.value - $0.first!.value) >= 1073741824 },detail:localized("Swap increased at least 1 GiB over 15 minutes with warning or critical pressure.") + holders())
        if pressure == .normal, settings.enabledRules.contains(.swapGrowth), snapshot.system.memory.swapUsed != nil, let i = retained.lastIndex(where: { $0.category == .swapGrowth && $0.recoveredAt == nil }) {
            retained[i].observationSuspended = false; retained[i].recoveredAt = now; retained[i].updatedAt = now; retained[i].notificationEligible = false; updates.append(retained[i])
        }
        var appNames: [String:String] = [:]
        for group in applications ?? ResourceGroup.applications(snapshot, sortedByMemory: false) where !settings.excludedApplications.contains(group.id) {
            // One pass gives the same values as group.cpuPercent/memoryMethod (same summation order); the memory total is
            // computed only when it is used, as before.
            var cpuSum = 0.0, cpuComplete = true, memoryComplete = true, included = 0, skipped = false, memorySum: UInt64 = 0
            var firstMethod: MemoryMethod?, mixedMethods = false
            // A process in an excluded project never counts toward its app's alerts, as it never counts toward its app's history.
            let hidesProjects = !settings.excludedProjects.isEmpty
            for process in group.processes {
                if hidesProjects, let path = process.projectPath, settings.excludedProjects.contains(path) { skipped = true; continue }
                included += 1
                if let value = process.cpuPercent { cpuSum += value } else { cpuComplete = false }
                if let bytes = process.memoryBytes {
                    memorySum &+= bytes
                    if let firstMethod { if firstMethod != process.memoryMethod { mixedMethods = true } } else { firstMethod = process.memoryMethod }
                } else { memoryComplete = false }
            }
            let memoryMethod: MemoryMethod = mixedMethods ? .mixed : firstMethod ?? .unavailable
            let cpu = cpuComplete && included > 0 ? cpuSum : nil
            let groupMemory: UInt64? = memoryComplete && memoryMethod != .mixed && memoryMethod != .unavailable ? (skipped ? memorySum : group.memoryBytes) : nil
            appNames[group.id] = group.name
            observe(.appCPU,group.id,cpu,300,name:group.name,condition: { points in
                guard let average = Self.timeWeightedAverage(points, windowStart: now.addingTimeInterval(-300)) else { return points.first!.value >= Double(snapshot.system.logicalCPUCount) * 25 }
                return average >= Double(snapshot.system.logicalCPUCount) * 25
            },detail:localizedFormat("%@: raw CPU %@%% of one core; threshold 25%% of %ld logical cores averaged over five minutes.",group.name,String(cpu ?? 0),snapshot.system.logicalCPUCount))
            observe(.appMemoryGrowth,group.id,memoryMethod == .mixed || memoryMethod == .unavailable ? nil : groupMemory.map { Double($0) },1800,memoryMethod,name:group.name,condition: { $0.count > 1 && $0.last!.value - $0.first!.value >= 1073741824 && $0.last!.value >= $0.first!.value * 1.25 },detail:localizedFormat("%@ memory increased at least 1 GiB and 25%% over 30 continuously observed minutes, to %@ (%@).",group.name,groupMemory.map(Self.bytesText) ?? localized("Unavailable"),localized(memoryMethod.rawValue)))
        }
        for volume in snapshot.system.volumes where volume.isStartup {
            observe(.diskCapacity,volume.id,volume.available.map { Double($0) },300,name:volume.name,condition: { $0.allSatisfy { $0.value < Double(settings.diskThresholdBytes) } },detail:localizedFormat("%@ has %@ available, below your %@ threshold, for five minutes. %@",volume.name,volume.available.map(Self.bytesText) ?? localized("Unavailable"),Self.bytesText(settings.diskThresholdBytes),volume.definition))
        }
        var listeners = Set<String>()
        // A listener in an excluded project never qualifies, so its project name never enters an event's detail.
        for process in snapshot.processes where process.projectPath != nil && !process.endpoints.isEmpty && process.portAvailability == .available && !settings.excludedApplications.contains(process.applicationID) && !settings.excludedProjects.contains(process.projectPath!) && ["node", "node.js", "python", "swift"].contains(process.runtime?.lowercased() ?? "") {
            guard let cpu = process.cpuPercent else { continue }
            let identity = process.id + ":" + process.endpoints.map(\.id).sorted().joined(separator:",")
            listeners.insert(identity)
            if listenerSince[identity] == nil { listenerSince[identity] = now }
            func average(_ points: ArraySlice<Point>) -> Double? { Self.timeWeightedAverage(points, windowStart: now.addingTimeInterval(-1800)) }
            let project = process.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? localized("Unknown project")
            let ports = Array(Set(process.endpoints.map(\.port))).sorted().map(String.init).joined(separator: ", ")
            observe(.lowActivityServer,identity,cpu,1800,name:process.name,condition: { points in
                guard now.timeIntervalSince(listenerSince[identity] ?? now) >= 7200, let value = average(points) else { return false }
                return value < 1
            },recoveryCondition: { points in
                guard let value = average(points) else { return false }
                return value >= 1
            },detail:localizedFormat("%@ in project %@ on TCP %@: continuously observed for at least 2 hours; average CPU below 1%% of one core in the last 30 minutes. No client or traffic measurement is implied.",process.name,project,ports))
        }
        for identity in Array(listenerSince.keys) where !listeners.contains(identity) { listenerSince.removeValue(forKey:identity) }
        var unobserved: [Key] = []
        for (key, window) in windows where window.stamp != stamp { unobserved.append(key) }
        for key in unobserved {
            windows.removeValue(forKey:key)
            guard openKeys.contains(key) else { continue }
            updates += suspend(key.category,entity:key.entity)
        }
        for i in updates.indices where updates[i].category == .appCPU && !updates[i].observationSuspended {
            let points = windows[Key(category: .appCPU, entity: updates[i].entityID)]?.active ?? []
            let raw = Self.timeWeightedAverage(points, windowStart: now.addingTimeInterval(-300)) ?? points.last?.value ?? 0
            let name = appNames[updates[i].entityID] ?? updates[i].entityName ?? updates[i].entityID
            updates[i].detail = localizedFormat("%@: five-minute average %.1f%% of one core (%.2f cores); %.1f%% of this Mac's %ld logical cores.",name,raw,raw / 100,raw / Double(max(1,snapshot.system.logicalCPUCount)),snapshot.system.logicalCPUCount)
            if let index = retained.firstIndex(where: { $0.id == updates[i].id }) { retained[index].detail = updates[i].detail }
        }
        // An alert that stopped being observed and recovered in the same sample is reported once, as it ended up.
        guard updates.count > 1 else { return updates }
        var reported = Set<UUID>()
        return updates.reversed().filter { reported.insert($0.id).inserted }.reversed()
    }
}


extension AlertEvent {
    private enum CodingKeys: String, CodingKey { case id, category, entityID, entityName, title, detail, startedAt, updatedAt, recoveredAt, notificationEligible, observationSuspended, lastNotificationAt, dismissedAt }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        id = try c.decode(UUID.self,forKey:.id); category = try c.decode(AlertCategory.self,forKey:.category)
        entityID = try c.decode(String.self,forKey:.entityID); entityName = try c.decodeIfPresent(String.self,forKey:.entityName); title = try c.decode(String.self,forKey:.title); detail = try c.decode(String.self,forKey:.detail)
        startedAt = try c.decode(Date.self,forKey:.startedAt); updatedAt = try c.decode(Date.self,forKey:.updatedAt)
        recoveredAt = try c.decodeIfPresent(Date.self,forKey:.recoveredAt)
        notificationEligible = try c.decodeIfPresent(Bool.self,forKey:.notificationEligible) ?? false
        observationSuspended = try c.decodeIfPresent(Bool.self,forKey:.observationSuspended) ?? true
        lastNotificationAt = try c.decodeIfPresent(Date.self,forKey:.lastNotificationAt)
        dismissedAt = try c.decodeIfPresent(Date.self,forKey:.dismissedAt)
    }
}

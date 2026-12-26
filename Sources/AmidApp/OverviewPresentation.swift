import Foundation
import AmidCore

/// Lightweight display values only; never retains raw processes or resource groups.
struct OverviewPresentation {
    struct AgentLine: Identifiable {
        var id: String, name: String, place: String, running: String, quiet: String?
        var cpu: String, spokenCPU: String, memory: String, ports: String?, portsRead: Bool
    }
    struct ApplicationRow: Identifiable {
        var id: String
        var name: String
        var kind: GroupKind
        var processCount: Int
        var memoryMethod: MemoryMethod
        var memoryBytes: UInt64?
        var cpuPercent: Double?
    }
    struct ProjectRow: Identifiable {
        var id: String
        var name: String
        var memoryBytes: UInt64?
        var cpuPercent: Double?
        /// Distinct listening ports, numerically ascending (IPv4 and IPv6 listeners on one port count once).
        var portNumbers: [UInt16]
        var portsRead: Bool
        var ports: String { portNumbers.map(String.init).joined(separator: ", ") }
    }
    var system = SystemSnapshot()
    var availability: Availability = .unavailable
    var timestamp: Date?
    /// The five busiest agents, with what all of them use together.
    var agents: [AgentLine] = []
    var agentCount = 0
    var agentUsage: String?
    /// False when monitoring had stopped by this reading.
    var live = true
    /// What ended agents left running, in one sentence.
    var leftRunning: String?
    var leftRunningID: String?
    /// Who holds the most memory, with every process counted once.
    var holders: [MemoryHolder] = []
    /// Busiest by CPU across every group but the agents above, so no memory ordering can hide the top consumer.
    var busiest: [ApplicationRow] = []
    var projects: [ProjectRow] = []
    var groupCount = 0
    var projectCount = 0
    var listenerCount = 0
    var inaccessibleCount = 0
    /// Sum of every readable process's CPU, as a share of the Mac. Nil without any reading.
    var attributedCPU: Double?
    /// System CPU that no readable process accounts for: the kernel, processes macOS keeps private, and processes that
    /// started and ended between samples. Host ticks and per-process counters are read at slightly different moments,
    /// so this is an estimate, clamped at zero, and shown only when it is material.
    var unattributedCPU: Double? {
        guard let total = system.cpuPercent, let attributedCPU, total.isFinite else { return nil }
        let gap = total - attributedCPU
        return gap >= 5 ? gap : nil
    }

    init() {}
    init(snapshot: Snapshot, applications: [ResourceGroup], projects: [ResourceGroup], agents rows: [AgentRow] = [], leftovers: [AgentLeftover] = [], live: Bool = true) {
        system = snapshot.system; availability = snapshot.availability; timestamp = snapshot.timestamp
        func row(_ group: ResourceGroup) -> ApplicationRow {
            ApplicationRow(id: group.id, name: group.name, kind: group.kind, processCount: group.processes.count,
                           memoryMethod: group.memoryMethod, memoryBytes: group.memoryBytes, cpuPercent: group.cpuPercent)
        }
        let cores = snapshot.system.logicalCPUCount
        agentCount = rows.count
        agentUsage = agentsUsage(rows, cores: cores); self.live = live
        agents = AgentRow.busiest(rows).prefix(5).map {
            AgentLine(id: $0.id, name: $0.name, place: $0.place, running: durationText($0.age), quiet: $0.quiet, cpu: $0.cpu(cores: cores), spokenCPU: $0.usage.cpuPercent == nil ? localized("Unavailable") : $0.cpuDetail(cores: cores), memory: $0.memory, ports: $0.ports, portsRead: $0.portsRead)
        }
        leftRunning = leftRunningText(leftovers, now: snapshot.timestamp); leftRunningID = leftovers.first?.id
        holders = MemoryHolder.largest(4, applications: applications, sessions: rows.map(\.session))
        let owned = Set(rows.flatMap { $0.session.processes.map(\.identity) })
        // Compute each total once, then rank; only groups with a CPU reading can be "busiest".
        var measured: [(group: ResourceGroup, cpu: Double)] = []
        measured.reserveCapacity(applications.count)
        for group in applications {
            let group = owned.isEmpty ? group : ResourceGroup(id: group.id, name: group.name, processes: group.processes.filter { !owned.contains($0.identity) })
            if let cpu = group.cpuPercent { measured.append((group, cpu)) }
        }
        measured.sort { (lhs, rhs) -> Bool in lhs.cpu == rhs.cpu ? lhs.group.id < rhs.group.id : lhs.cpu > rhs.cpu }
        busiest = measured.prefix(4).map { row($0.group) }
        self.projects = projects.prefix(4).map {
            ProjectRow(id: $0.id, name: $0.name, memoryBytes: $0.memoryBytes, cpuPercent: $0.cpuPercent,
                       portNumbers: Self.distinctPorts($0.processes), portsRead: $0.processes.allSatisfy { $0.portAvailability == .available })
        }
        var raw = 0.0, known = false
        for group in applications { if let cpu = group.cpuPercent { raw += cpu; known = true } }
        attributedCPU = known ? raw / Double(max(1, cores)) : nil
        inaccessibleCount = snapshot.inaccessibleCount
        groupCount = applications.count
        projectCount = projects.count
        listenerCount = Self.listenerCount(snapshot.processes)
    }
    /// Listeners as the Ports screen shows them: one per process and port, so an IPv4 + IPv6 pair counts once
    /// while two different owners of one port still count twice.
    static func listenerCount(_ processes: [ProcessSample]) -> Int {
        processes.reduce(0) { total, process in total + Set(process.endpoints.map(\.port)).count }
    }
    static func distinctPorts(_ processes: [ProcessSample]) -> [UInt16] {
        Array(Set(processes.flatMap { $0.endpoints.map(\.port) })).sorted()
    }
}

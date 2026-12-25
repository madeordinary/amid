import Foundation

/// Who holds memory right now, with every process counted once: agents with all they started, and otherwise by application.
/// A virtual machine or Simulator is its own holder, because nothing ties it to the agent or app that asked for it.
public struct MemoryHolder: Identifiable, Sendable {
    public enum Kind: Hashable, Sendable { case agents(count: Int), virtualMachine(String), application(String) }
    public let kind: Kind
    public let memoryBytes: UInt64
    private let name: String
    public var id: Kind { kind }
    public var title: String {
        switch kind {
        case .agents(let count): localizedFormat("%ld agents", count)
        case .virtualMachine: localized("Virtual machine")
        case .application: name
        }
    }
    /// The application behind it, unless it is the agents together.
    public var applicationID: String? {
        switch kind {
        case .virtualMachine(let id), .application(let id): id
        case .agents: nil
        }
    }
    /// Nothing says which agent or app asked for a virtual machine or a Simulator.
    public var isShared: Bool {
        switch kind {
        case .virtualMachine: true
        case .application(let id): id.hasPrefix("simruntime:")
        case .agents: false
        }
    }
    static func isVirtualMachine(_ applicationID: String) -> Bool { applicationID.hasSuffix("/com.apple.Virtualization.VirtualMachine") }

    /// `excluded` leaves processes out entirely, for text that is saved or sent as a notification.
    public static func largest(_ count: Int, applications: [ResourceGroup], sessions: [AgentSession], excluding excluded: (ProcessSample) -> Bool = { _ in false }) -> [MemoryHolder] {
        func total(_ processes: some Sequence<ProcessSample>) -> UInt64 { processes.reduce(0) { excluded($1) ? $0 : $0 &+ ($1.memoryBytes ?? 0) } }
        let owned = Set(sessions.flatMap(\.processes).map(\.identity))
        var holders = applications.map { group in
            MemoryHolder(kind: isVirtualMachine(group.id) ? .virtualMachine(group.id) : .application(group.id),
                         memoryBytes: total(group.processes.lazy.filter { !owned.contains($0.identity) }), name: group.name)
        }
        let running = sessions.filter { !excluded($0.root) }
        holders.append(MemoryHolder(kind: .agents(count: running.count), memoryBytes: total(running.flatMap(\.processes)), name: ""))
        return Array(holders.filter { $0.memoryBytes > 0 }.sorted { ($1.memoryBytes, $0.title) < ($0.memoryBytes, $1.title) }.prefix(count))
    }
}

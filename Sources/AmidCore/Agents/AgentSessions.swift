import Foundation

/// A coding agent Amid recognizes from its executable alone. A tool that runs as a Node script (Gemini CLI, some Copilot
/// installs) is only `node` here, and stays unrecognized: telling it apart would mean reading its arguments.
public enum AgentTool: String, Sendable, CaseIterable {
    case claudeCode = "Claude Code CLI", codex = "Codex CLI", antigravity = "Antigravity CLI", copilot = "GitHub Copilot CLI", opencode = "opencode"
    public init?(runtime: String?) { guard let runtime, let tool = AgentTool(rawValue: runtime) else { return nil }; self = tool }
    /// Product names, so not localized.
    public var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .copilot: "GitHub Copilot"
        case .opencode: "opencode"
        }
    }
}

/// One running agent: the outermost agent process and everything Amid saw it start. An agent started by another agent
/// belongs to the outer one, so every process is counted in at most one session.
public struct AgentSession: Identifiable, Sendable {
    public let tool: AgentTool
    public let root: ProcessSample
    /// The agent first, then the rest in snapshot order.
    public let processes: [ProcessSample]
    /// Since when all of it together has averaged less than 1% of one core in every minute. It says nothing about why: an agent that waits for its
    /// user, has finished or waits for an answer looks the same from outside.
    public var quietSince: Date? = nil
    /// Processes it started that macOS didn't let Amid read, so its totals are at least what is shown.
    public var unreadCount = 0
    public var id: String { root.id }
    public var projectPath: String? { root.projectPath }
    public var startedAt: Date { root.identity.startDate }
    /// The folder it works in, below its project's own folder. Tells agents in one project apart.
    public var folder: String? {
        guard let project = root.projectPath, let folder = root.workingDirectory, folder.hasPrefix(project + "/") else { return nil }
        return String(folder.dropFirst(project.count + 1))
    }
    public var usage: ResourceGroup { ResourceGroup(id: id, name: tool.title, processes: processes) }
    /// Ports opened by what the agent started. The agent's own private loopback port says nothing about its work.
    public var listeners: [Endpoint] { processes.dropFirst().filter { AgentTool(runtime: $0.runtime) == nil }.flatMap(\.endpoints) }
    public struct Row: Identifiable, Sendable {
        public let process: ProcessSample
        /// 0 for the agent, 1 for what it started, and so on. A detached process counts as started by the agent.
        public let depth: Int
        public var id: String { process.id }
    }
    /// The processes as a tree, oldest first under each parent, so rows keep their places while usage changes.
    public var outline: [Row] {
        let known = Set(processes.map(\.identity.pid)), rootPID = root.identity.pid
        let children = Dictionary(grouping: processes.dropFirst()) { known.contains($0.parentPID) && $0.parentPID != $0.identity.pid ? $0.parentPID : rootPID }
        var rows: [Row] = [], waiting = [(process: root, depth: 0)], placed: Set<Int32> = []
        while let next = waiting.popLast() {
            guard placed.insert(next.process.identity.pid).inserted else { continue }
            rows.append(Row(process: next.process, depth: next.depth))
            let started = (children[next.process.identity.pid] ?? []).sorted { ($0.identity.startDate, $0.identity.pid) > ($1.identity.startDate, $1.identity.pid) }
            waiting += started.map { (process: $0, depth: next.depth + 1) }
        }
        // Parents recorded a moment apart could point at each other; nothing is dropped for it.
        return rows + processes.filter { !placed.contains($0.identity.pid) }.map { Row(process: $0, depth: 1) }
    }
}

/// Processes an agent started that are still running after it ended. Never evidence that they are safe to stop: a server may
/// have been left on purpose.
public struct AgentLeftover: Identifiable, Sendable {
    public let sessionID: String
    public let tool: AgentTool
    public let projectPath: String?
    /// The agent ended between these two samples. They are far apart when Amid was not watching.
    public let lastSeen: Date, endedBy: Date
    public let processes: [ProcessSample]
    public var id: String { sessionID }
    public var usage: ResourceGroup { ResourceGroup(id: id, name: tool.title, processes: processes) }
    public var listeners: [Endpoint] { processes.flatMap(\.endpoints) }
}

public struct AgentActivity: Sendable {
    public var sessions: [AgentSession] = []
    public var leftovers: [AgentLeftover] = []
    public init() {}
}

/// Follows which agent started which process, from the parent recorded in each sample. Kept in memory only. It cannot see a
/// process that started and lost its parent between two samples, or before Amid launched; those are never guessed.
public struct AgentTracker: Sendable {
    /// Dates are what is shown. `seenAt` and `endedAt` are on the tracker's own clock and decide how long something took.
    private struct Origin: Sendable {
        let tool: AgentTool, projectPath: String?, program: UInt64?
        var lastSeen: Date, seenAt: TimeInterval
        var ended: (by: Date, at: TimeInterval)?
        /// It runs another program now, which ended it for good.
        var replaced = false
        var quiet = Quiet()
    }
    /// A stretch of little CPU use, with the CPU seconds used in its last minute.
    private struct Quiet: Sendable { var since: Date?; var used: [(at: TimeInterval, seconds: Double)] = [] }
    private var origins: [ProcessIdentity: Origin] = [:]
    private var owners: [ProcessIdentity: ProcessIdentity] = [:]
    /// Every agent each process was seen under, the closest first. Any of them can be the one that goes on running.
    private var starters: [ProcessIdentity: [ProcessIdentity]] = [:]
    private var passed = SampleClock()
    private var clock: TimeInterval { passed.time }
    /// Agents hand work to a successor, and helpers take a moment to exit; neither is left over.
    public static let grace: TimeInterval = 600
    /// Share of one core, over a minute. Idle agents measured 0 to 0.4% with a blip of 1 to 6% every few minutes, and agents
    /// waiting for their model a steady 1.2% and more (nine agents for 12 minutes, 2026-12-25).
    static let quietShare = 0.01, quietWindow: TimeInterval = 60
    /// Longer than this between two samples, and nobody knows what happened in between.
    static let quietGap = SampleClock.tolerance
    public init() {}
    public mutating func reset() { origins.removeAll(); owners.removeAll(); starters.removeAll(); passed.pause() }

    public mutating func observe(_ snapshot: Snapshot) -> AgentActivity {
        // A failed reading says nothing about what has ended.
        guard snapshot.availability == .available else { return AgentActivity() }
        let processes = snapshot.processes, now = snapshot.timestamp, clockWasSet = passed.advance(to: snapshot)
        guard !owners.isEmpty || processes.contains(where: { AgentTool(runtime: $0.runtime) != nil }) else { return AgentActivity() }
        var index: [Int32: Int] = Dictionary(minimumCapacity: processes.count)
        for (position, process) in processes.enumerated() { index[process.identity.pid] = position }
        func parent(_ position: Int) -> Int? {
            let child = processes[position]
            guard child.parentPID > 1, let candidate = index[child.parentPID], candidate != position else { return nil }
            // A parent that started after its child is another process that took over the PID.
            return processes[candidate].identity.startDate <= child.identity.startDate ? candidate : nil
        }
        // An update can rename a running agent's file, which loses its label but does not end it. Running another program does.
        var renamed: [Int: AgentTool] = [:]
        for (owner, origin) in origins { if let position = index[owner.pid], AgentTool(runtime: processes[position].runtime) == nil, processes[position].identity == owner {
            if let before = origin.program, let program = processes[position].program, program != before { origins[owner]?.replaced = true; continue }
            if origin.replaced { continue }
            renamed[position] = origin.tool
        } }
        func tool(_ position: Int) -> AgentTool? { AgentTool(runtime: processes[position].runtime) ?? (renamed.isEmpty ? nil : renamed[position]) }
        var living: [Int?] = Array(repeating: nil, count: processes.count), above: [[ProcessIdentity]] = Array(repeating: [], count: processes.count), visited = [Bool](repeating: false, count: processes.count)
        /// The outermost running agent above this process, or itself.
        func agent(_ start: Int) -> Int? {
            var path: [Int] = [], position: Int? = start
            while let current = position, !visited[current] { visited[current] = true; path.append(current); position = parent(current) }
            var found = position.flatMap { living[$0] }, agents = position.map { above[$0] } ?? []
            for current in path.reversed() {
                if tool(current) != nil { agents.insert(processes[current].identity, at: 0); if found == nil { found = current } }
                living[current] = found; above[current] = agents
            }
            return living[start]
        }
        func isRunning(_ identity: ProcessIdentity) -> Bool { index[identity.pid].map { processes[$0].identity == identity } ?? false || snapshot.unread?.contains(identity) == true }
        var nextOwners: [ProcessIdentity: ProcessIdentity] = [:], nextOrigins: [ProcessIdentity: Origin] = [:], nextStarters: [ProcessIdentity: [ProcessIdentity]] = [:]
        for position in processes.indices {
            let identity = processes[position].identity
            if let root = agent(position) {
                let session = processes[root]
                nextOwners[identity] = session.identity
                // An outer agent that still runs but is above these no longer, or can't be read right now, did start them.
                nextStarters[identity] = above[position] + (starters[session.identity] ?? []).filter { !above[position].contains($0) && isRunning($0) }
                if nextOrigins[session.identity] == nil, let tool = tool(root) {
                    nextOrigins[session.identity] = Origin(tool: tool, projectPath: session.projectPath, program: session.program ?? origins[session.identity]?.program, lastSeen: now, seenAt: clock)
                }
            }
        }
        /// Where the closest agent that still runs is now, of those that started it; otherwise the session it was seen in.
        func session(of identity: ProcessIdentity) -> ProcessIdentity? {
            for agent in starters[identity] ?? [] { if let position = index[agent.pid], processes[position].identity == agent, let root = living[position] { return processes[root].identity } }
            return owners[identity]
        }
        /// A detached process keeps its session, and passes it on to what it starts.
        func inherited(_ start: Int) -> (owner: ProcessIdentity, from: ProcessIdentity)? {
            var position: Int? = start, steps = 0
            while let current = position, steps <= processes.count {
                let identity = processes[current].identity
                if let owner = session(of: identity) { return (owner, identity) }
                position = parent(current); steps += 1
            }
            return nil
        }
        func keep(_ identity: ProcessIdentity, with owner: ProcessIdentity, from source: ProcessIdentity) {
            if nextOrigins[owner] == nil {
                guard var origin = origins[owner] else { return }
                origin.quiet = Quiet() // The agent itself was not measured.
                // Running but unreadable is not ended. A time still to come is left from before the clock was set back.
                if !origin.replaced, snapshot.unread?.contains(owner) == true { origin.lastSeen = now; origin.seenAt = clock; origin.ended = nil }
                else if origin.ended.map({ $0.by > now }) ?? true { origin.ended = (now, origin.ended?.at ?? clock) }
                nextOrigins[owner] = origin
            }
            // Nor is anything left behind while another agent that started it runs, readable or not.
            if starters[source]?.contains(where: { $0 != owner && snapshot.unread?.contains($0) == true }) == true { nextOrigins[owner]?.ended = nil }
            nextOwners[identity] = owner; nextStarters[identity] = starters[source]
        }
        for position in processes.indices where living[position] == nil {
            if let (owner, source) = inherited(position) { keep(processes[position].identity, with: owner, from: source) }
        }
        // One that is running but could not be read this time still belongs to its agent, and counts again once it can be.
        for identity in snapshot.unread ?? [] { if let owner = session(of: identity) { keep(identity, with: owner, from: identity) } }
        let previous = origins
        owners = nextOwners; origins = nextOrigins; starters = nextStarters
        // An unread process belongs to the agent its nearest readable ancestor belongs to.
        var unread: [ProcessIdentity: Int] = [:]
        if let parents = snapshot.unreadParents {
            for start in parents.values {
                var pid = start, steps = 0
                while let next = parents[pid], steps < parents.count { pid = next; steps += 1 }
                if let position = index[pid], let owner = owners[processes[position].identity] { unread[owner, default: 0] += 1 }
            }
        }
        // A detached one has no ancestor to find it by.
        for identity in snapshot.unread ?? [] where snapshot.unreadParents?[identity.pid] == nil {
            if let owner = owners[identity], owner != identity { unread[owner, default: 0] += 1 }
        }

        var members: [ProcessIdentity: [ProcessSample]] = [:], roots: [ProcessIdentity: ProcessSample] = [:]
        for process in processes {
            guard let owner = owners[process.identity] else { continue }
            // An agent that runs another program now has ended, and what it became was left running.
            if owner == process.identity, origins[owner]?.ended == nil { roots[owner] = process } else { members[owner, default: []].append(process) }
        }
        var activity = AgentActivity()
        for (owner, origin) in origins {
            if let root = roots[owner] {
                var session = AgentSession(tool: origin.tool, root: root, processes: [root] + (members[owner] ?? []))
                session.unreadCount = unread[owner] ?? 0
                let quiet = quiet(session, before: clockWasSet ? nil : previous[owner], now: now)
                session.quietSince = quiet.since; origins[owner]?.quiet = quiet
                activity.sessions.append(session)
            } else if let ended = origin.ended, clock - ended.at >= Self.grace, let left = members[owner] {
                activity.leftovers.append(AgentLeftover(sessionID: owner.id, tool: origin.tool, projectPath: origin.projectPath,
                                                        lastSeen: origin.lastSeen, endedBy: ended.by, processes: left))
            }
        }
        // Oldest first, so rows keep their places while usage changes.
        activity.sessions.sort { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
        activity.leftovers.sort { ($0.endedBy, $0.id) < ($1.endedBy, $1.id) }
        return activity
    }
    /// Work ends a quiet stretch, and so does anything that could not be measured.
    private func quiet(_ session: AgentSession, before: Origin?, now: Date) -> Quiet {
        guard session.unreadCount == 0, session.processes.allSatisfy({ $0.cpuPercent != nil }), let cpu = session.usage.cpuPercent else { return Quiet() }
        let low = Quiet(since: cpu / 100 < Self.quietShare ? now : nil)
        guard let before, before.quiet.since != nil else { return low }
        let interval = clock - before.seenAt
        guard (0...Self.quietGap).contains(interval) else { return low }
        var quiet = before.quiet
        quiet.used.removeAll { clock - $0.at >= Self.quietWindow }
        quiet.used.append((clock, cpu / 100 * interval))
        return quiet.used.reduce(0) { $0 + $1.seconds } < Self.quietShare * Self.quietWindow ? quiet : low
    }
}

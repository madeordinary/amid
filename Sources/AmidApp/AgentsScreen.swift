import SwiftUI
import AmidCore

/// What a list says about one agent: the same words on the Agents screen, on Overview and in the menu bar panel.
struct AgentRow: Identifiable {
    let session: AgentSession
    let name: String
    let now: Date
    let usage: ResourceGroup
    let cpuSort: Double
    let memorySort: UInt64
    var id: String { session.id }
    init(_ session: AgentSession, name: String, now: Date) {
        self.session = session; self.name = name; self.now = now; usage = session.usage
        cpuSort = usage.cpuPercent ?? -1; memorySort = usage.memoryBytes ?? 0
    }
    var age: TimeInterval { now.timeIntervalSince(session.startedAt) }
    /// Its tool, and the folder that tells it apart from another agent in the same project.
    var place: String { agentPlace(session) }
    /// Below five minutes it is only a pause.
    var quiet: String? { session.quietSince.map { now.timeIntervalSince($0) }.flatMap { $0 >= 300 ? durationText($0) : nil } }
    var ports: String? { portList(session.listeners) }
    var portsRead: Bool { session.unreadCount == 0 && session.processes.allSatisfy { $0.portAvailability == .available } }
    var portsSeen: String { ports ?? localized(portsRead ? "None" : "Some ports can't be read") }
    var cpuIncomplete: Bool { usage.cpuPercent != nil && (session.unreadCount > 0 || session.processes.contains { $0.cpuPercent == nil }) }
    var incomplete: Bool { session.unreadCount > 0 || session.processes.contains { $0.memoryBytes == nil } }
    var memory: String { memoryText(usage) + (atLeast ? "+" : "") }
    private var atLeast: Bool { incomplete && usage.memoryBytes != nil }
    var memoryDetail: String { atLeast ? localizedFormat("at least %@", memoryText(usage)) : memory }
    func cpu(cores: Int) -> String { shareText(usage.cpuPercent, cores: cores) + (cpuIncomplete ? "+" : "") }
    func cpuDetail(cores: Int) -> String { cpuIncomplete ? localizedFormat("at least %@", shareText(usage.cpuPercent, cores: cores)) : cpu(cores: cores) }
    func matches(_ search: String) -> Bool { found(search, in: [name, place, ports ?? ""] + session.processes.map(\.name)) }
    /// The busiest first; among equals the one that started first, so idle agents keep their places.
    static func busiest(_ rows: [AgentRow]) -> [AgentRow] { rows.sorted { ($1.cpuSort, $0.session.startedAt, $0.id) < ($0.cpuSort, $1.session.startedAt, $1.id) } }
}
func found(_ search: String, in texts: [String]) -> Bool {
    let wanted = search.trimmingCharacters(in: .whitespaces)
    return wanted.isEmpty || texts.contains { $0.localizedCaseInsensitiveContains(wanted) }
}
extension AgentLeftover {
    func matches(_ search: String, project: String?) -> Bool { found(search, in: [tool.title, project ?? "", portList(listeners) ?? ""] + processes.map(\.name)) }
}
func agentPlace(_ session: AgentSession) -> String { session.folder.map { localizedFormat("%@ in %@", session.tool.title, $0) } ?? session.tool.title }
func agentsCount(_ count: Int, live: Bool) -> String {
    if count == 0 { return live ? localized("No agents running") : localized("No agents when monitoring stopped") }
    return localizedFormat(live ? "%ld agents running" : "%ld agents when monitoring stopped", count)
}
/// "25.4% of this Mac's CPU and at least 2.8 GB of memory", or nil without a reading.
func agentsUsage(_ rows: [AgentRow], cores: Int) -> String? {
    let all = ResourceGroup(id: "agents", name: "", processes: rows.flatMap(\.session.processes))
    guard let cpu = all.cpuPercent, all.memoryBytes != nil else { return nil }
    return localizedFormat("%@ of this Mac's CPU and %@ of memory", rows.contains(where: \.cpuIncomplete) ? localizedFormat("at least %@", macShare(cpu, cores: cores)) : macShare(cpu, cores: cores), rows.contains(where: \.incomplete) ? localizedFormat("at least %@", memoryText(all)) : memoryText(all))
}

struct AgentsScreen: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\AgentRow.cpuSort, order: .reverse)]
    @State private var cleanupText: CleanupText?
    private struct CleanupText: Identifiable { let id = UUID(), text: String }
    var body: some View {
        // Hidden: no live rows, like the other screens.
        let allLeftovers = model.fullWindowVisible ? model.leftovers : []
        let leftovers = allLeftovers.filter { $0.matches(search, project: $0.projectPath.map(model.agentName)) }
        let all = model.fullWindowVisible ? model.agentRows.sorted(using: sortOrder) : []
        let rows = all.filter { $0.matches(search) }
        VStack(alignment: .leading, spacing: 14) {
            KeepAwakeNote(keepAwake: model.keepAwake)
            if !model.fullWindowVisible { Spacer(minLength: 0) }
            else {
                HStack(spacing: 12) {
                    Picker("Show", selection: $model.showsLeftRunning) {
                        Text(verbatim: localizedFormat("Running %ld", all.count)).tag(false)
                        Text(verbatim: localizedFormat("Left running %ld", allLeftovers.count)).tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    SearchField(prompt: localized("Search projects, tools, ports or processes"), text: $search, request: model.searchRequest)
                    if model.showsLeftRunning {
                        let processes = allLeftovers.flatMap(\.processes)
                        if !processes.isEmpty {
                            Text(verbatim: localizedFormat("%ld processes", processes.count) + ", " + memoryText(ResourceGroup(id: "left", name: "", processes: processes))).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
                        }
                        Button("List for your AI…") { cleanupText = CleanupText(text: model.cleanupListText) }.help("Text you can paste into any agent, so it knows what was left behind and what must stay")
                            .disabled(!model.readingsAreLive)
                    }
                }
                if model.showsLeftRunning { LeftRunningList(model: model, leftovers: leftovers, searching: !allLeftovers.isEmpty) }
                else if all.isEmpty { nothing.frame(maxHeight: .infinity) }
                else {
                    GeometryReader { geometry in
                        HStack(alignment: .top, spacing: 18) {
                            running(rows).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            details(rows).frame(width: min(420, max(280, geometry.size.width * 0.4)))
                        }
                    }
                }
            }
        }.padding(24)
            .onChange(of: rows.map(\.id), initial: true) { _, ids in
                // Chosen once, so the details don't jump to another agent when the order changes.
                if let first = ids.first, !ids.contains(model.selectedAgentID ?? "") { model.selectedAgentID = first }
            }
            .onChange(of: model.agentNavigationRevision) { search = "" }
            .sheet(item: $cleanupText) { CleanupListSheet(text: $0.text) }
    }
    @ViewBuilder
    private var nothing: some View {
        if model.readingsAreLive {
            EmptyState(title: localized("No agents running"), detail: localized("Amid recognizes Claude Code, Codex, Antigravity, GitHub Copilot and opencode by their program file. An agent that runs inside Node.js, such as Gemini CLI, shows as Node.js in Applications."), symbol: Destination.agents.symbol)
        } else {
            EmptyState(title: localized("No current readings"), detail: localized("Amid can't tell which agents are running until monitoring goes on."), symbol: "pause.circle")
        }
    }

    // MARK: The list
    @ViewBuilder
    private func running(_ rows: [AgentRow]) -> some View {
        let cores = model.snapshot.system.logicalCPUCount
        if rows.isEmpty { EmptyState(title: localized("No matches"), detail: localized("No agent matches this search."), symbol: "magnifyingglass") }
        else {
            Table(rows, selection: Binding(get: { model.selectedAgentID }, set: { if let id = $0 { model.selectedAgentID = id } }), sortOrder: $sortOrder) {
                TableColumn("Agent", value: \.name) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: row.place).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }.padding(.vertical, 3).help(Text(verbatim: row.session.root.workingDirectory ?? ""))
                }.width(min: 104, ideal: 116)
                TableColumn("Running", value: \.age) { row in Text(verbatim: durationText(row.age)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85) }.width(min: 70, ideal: 78)
                TableColumn("CPU", value: \.cpuSort) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.cpu(cores: cores)).monospacedDigit().help(Text(verbatim: coresText(row.usage.cpuPercent)))
                        if let quiet = row.quiet { Text(verbatim: localizedFormat("quiet %@", quiet)).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8) }
                    }
                }.width(min: 62, ideal: 72)
                TableColumn("Memory", value: \.memorySort) { row in Text(verbatim: row.memory).monospacedDigit().lineLimit(1) }.width(min: 58, ideal: 62)
            }.frame(minHeight: 120, maxHeight: .infinity)
        }
    }
    // MARK: The details
    private func details(_ rows: [AgentRow]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let row = rows.first(where: { $0.id == model.selectedAgentID }) ?? rows.first { agent(row) }
            else { DetailNote(localized("No matches")) }
        }.detailPanel()
    }
    @ViewBuilder
    private func agent(_ row: AgentRow) -> some View {
        let session = row.session, cores = model.snapshot.system.logicalCPUCount
        HStack(alignment: .top) {
            DetailHeading(title: row.name, subtitle: localizedFormat("%@, started %@", row.place, momentText(session.startedAt)))
            Spacer(minLength: 8)
            if let project = session.projectPath { Button("Show project") { model.openGroup(project, projects: true) } }
        }
        Facts(values: [(localized("CPU, share of this Mac"), row.cpuDetail(cores: cores)), (localized("Memory"), row.memoryDetail),
               (localized("Server ports"), row.portsSeen), (localized("Processes"), String(session.processes.count + session.unreadCount))])
        if let quiet = row.quiet { DetailNote(localizedFormat("Little CPU use for %@. It may be waiting for you, finished, or waiting for an answer from its service. Amid can only see what your Mac does.", quiet)) }
        if session.unreadCount > 0 {
            DetailNote(localizedFormat("%ld of its %ld processes can't be read. Its CPU and memory may be higher, and it may have other ports open.", session.unreadCount, session.processes.count + session.unreadCount))
        }
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.outline) { line in
                    ProcessLine(process: line.process, depth: line.depth, cores: cores) { model.selectedProcess = line.process }
                    Divider()
                }
            }
        }
    }
}

struct ProcessLine: View {
    let process: ProcessSample
    let depth: Int
    let cores: Int
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Text(verbatim: process.name).lineLimit(1).truncationMode(.middle)
                if let ports = portList(process.endpoints) { Text(verbatim: localizedFormat("port %@", ports)).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 0)
                Text(verbatim: shareText(process.cpuPercent, cores: cores)).monospacedDigit().frame(width: 50, alignment: .trailing)
                Text(verbatim: process.memoryBytes == nil ? "—" : bytes(process.memoryBytes)).monospacedDigit().lineLimit(1).frame(width: 68, alignment: .trailing)
            }.font(.callout).padding(.leading, CGFloat(min(depth, 4)) * 14).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain).help(localized("Open process details")).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }
}

// MARK: Keep awake
/// Why the last session ended early, or that the running one was interrupted. Nothing when all went as asked.
struct KeepAwakeNote: View {
    let keepAwake: KeepAwakeController
    var body: some View {
        if let text = keepAwakeNote(lastEnd: keepAwake.lastEnd, interrupted: keepAwake.interrupted) {
            Label { Text(verbatim: text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                .font(.callout).accessibilityElement(children: .combine)
        }
    }
}

/// The main window's control: the current end time, with every option behind it.
struct KeepAwakeMenu: View {
    @Bindable var model: AppModel
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: { Label { Text(verbatim: awakeText(model.keepAwake)) } icon: { Image(systemName: "cup.and.saucer") }.labelStyle(.titleAndIcon) }
            .fixedSize().help("Keep awake options")
            .popover(isPresented: $open, arrowEdge: .bottom) { KeepAwakeSection(model: model, inPanel: false).padding(18).frame(width: 380) }
    }
}
/// The menu bar panel's section and the main window's popover. The panel folds what is used less.
struct KeepAwakeSection: View {
    @Bindable var model: AppModel
    var inPanel = true
    @State private var unfolded = false
    @State private var time = Date()
    private var running: Bool { model.keepAwake.session != nil }
    private var full: Bool { !inPanel || unfolded }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "cup.and.saucer").foregroundStyle(running ? AnyShapeStyle(.teal) : AnyShapeStyle(.secondary)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: awakeText(model.keepAwake)).font(.callout.weight(.semibold))
                    if let end = model.keepAwake.endsAt {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(verbatim: localizedFormat("%@ left", durationText(end.timeIntervalSince(context.date)))).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if let session = model.keepAwake.session {
                        Text(verbatim: localizedFormat("Started %@", momentText(session.startedAt, now: Date()))).font(.caption).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
                Spacer()
                if inPanel { Button(unfolded ? "Less" : running ? "Change" : "More") { unfolded.toggle() } }
                if running { Button("Turn off") { model.keepAwake.stop() } }
            }.controlSize(.small)
            if !running || full {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                    ForEach(KeepAwakeChoice.allCases) { choice in
                        Toggle(isOn: Binding(get: { model.keepAwake.choice == choice }, set: { chosen in if chosen { model.startKeepAwake(choice) } else { model.keepAwake.stop() } })) { Text(verbatim: choice.title).fixedSize() }
                    }
                }.toggleStyle(.button).controlSize(.small).disabled(model.settingsLocked)
            }
            if full {
                HStack(spacing: 8) {
                    Text("Until a time you pick").font(.callout)
                    Spacer()
                    DatePicker("Until a time you pick", selection: $time, displayedComponents: .hourAndMinute).labelsHidden()
                    Button("Start") { model.startKeepAwake(untilTimeOf: time) }
                    if model.keepAwake.endsAt != nil { Button("Add 1 hour") { model.extendKeepAwake() } }
                }.controlSize(.small).disabled(model.settingsLocked)
                Toggle("Keep the display on too", isOn: Binding(get: { model.settings.keepAwakeDisplay }, set: { model.setKeepAwakeDisplay($0) }))
                    .font(.callout).disabled(model.settingsLocked)
            }
            KeepAwakeNote(keepAwake: model.keepAwake)
            Text(verbatim: keepAwakeLimits(hasBattery: model.hasBattery, floor: model.settings.keepAwakeBatteryFloor, display: model.settings.keepAwakeDisplay))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

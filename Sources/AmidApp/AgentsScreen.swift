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
    var place: String { session.folder.map { localizedFormat("%@ in %@", session.tool.title, $0) } ?? session.tool.title }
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
private func found(_ search: String, in texts: [String]) -> Bool {
    let wanted = search.trimmingCharacters(in: .whitespaces)
    return wanted.isEmpty || texts.contains { $0.localizedCaseInsensitiveContains(wanted) }
}
extension AgentLeftover {
    func matches(_ search: String, project: String?) -> Bool { found(search, in: [tool.title, project ?? "", portList(listeners) ?? ""] + processes.map(\.name)) }
}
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
    var body: some View {
        // Hidden: no live rows, like the other screens.
        let allLeftovers = model.fullWindowVisible ? model.leftovers : []
        let leftovers = allLeftovers.filter { $0.matches(search, project: $0.projectPath.map(model.agentName)) }
        let all = model.fullWindowVisible ? model.agentRows.sorted(using: sortOrder) : []
        let rows = all.filter { $0.matches(search) }
        VStack(alignment: .leading, spacing: 14) {
            KeepAwakeNote(keepAwake: model.keepAwake)
            if !model.fullWindowVisible { Spacer(minLength: 0) }
            else if all.isEmpty && allLeftovers.isEmpty { nothing.frame(maxHeight: .infinity) }
            else {
                GeometryReader { geometry in
                    HStack(alignment: .top, spacing: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            SearchField(prompt: localized("Search projects, tools, ports or processes"), text: $search, request: model.searchRequest)
                            if !leftovers.isEmpty { leftRunning(leftovers) }
                            if all.isEmpty { nothing } else { running(rows, of: all.count) }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        details(rows, leftovers).frame(width: min(420, max(280, geometry.size.width * 0.4)))
                    }
                }
            }
        }.padding(24)
            .onChange(of: rows.map(\.id) + leftovers.map(\.id), initial: true) { _, ids in
                // Chosen once, so the details don't jump to another agent when the order changes.
                if let first = ids.first, !ids.contains(model.selectedAgentID ?? "") { model.selectedAgentID = first }
            }
            .onChange(of: model.agentNavigationRevision) { search = "" }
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
    private func running(_ rows: [AgentRow], of count: Int) -> some View {
        let cores = model.snapshot.system.logicalCPUCount
        Text(verbatim: rows.count < count ? localizedFormat("%ld of %ld agents", rows.count, count) : agentsCount(count, live: model.readingsAreLive))
            .font(.headline)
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
    private func leftRunning(_ leftovers: [AgentLeftover]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Left running by agents that ended").font(.headline)
            // Three fit above the agents; more of them scroll.
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(leftovers) { leftover in
                        let selected = leftover.id == model.selectedAgentID
                        Button { model.selectedAgentID = leftover.id } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "hourglass").foregroundStyle(.orange).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: leftoverTitle(leftover)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                    Text(verbatim: leftoverOrigin(leftover, project: leftover.projectPath.map { model.agentName($0) })).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Text(verbatim: memoryText(leftover.usage)).monospacedDigit()
                            }.font(.callout).padding(.horizontal, 12).frame(height: 44)
                                .background(.orange.opacity(selected ? 0.24 : 0.09), in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    }
                }
            }.frame(height: CGFloat(min(3, leftovers.count) * 50 - 6)).scrollDisabled(leftovers.count <= 3)
        }
    }

    // MARK: The details
    private func details(_ rows: [AgentRow], _ leftovers: [AgentLeftover]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let leftover = leftovers.first(where: { $0.id == model.selectedAgentID }) { self.leftover(leftover) }
            else if let row = rows.first(where: { $0.id == model.selectedAgentID }) ?? rows.first { agent(row) }
            else { note(localized("No matches")) }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
    }
    @ViewBuilder
    private func agent(_ row: AgentRow) -> some View {
        let session = row.session, cores = model.snapshot.system.logicalCPUCount
        HStack(alignment: .top) {
            heading(row.name, localizedFormat("%@, started %@", row.place, momentText(session.startedAt)))
            Spacer(minLength: 8)
            if let project = session.projectPath { Button("Show project") { model.openGroup(project, projects: true) } }
        }
        facts([(localized("CPU, share of this Mac"), row.cpuDetail(cores: cores)), (localized("Memory"), row.memoryDetail),
               (localized("Ports it opened"), row.portsSeen), (localized("Processes"), String(session.processes.count + session.unreadCount))])
        if let quiet = row.quiet { note(localizedFormat("Little CPU use for %@. It may be waiting for you, finished, or waiting for an answer from its service. Amid can only see what your Mac does.", quiet)) }
        if session.unreadCount > 0 {
            note(localizedFormat("%ld of its %ld processes can't be read. Its CPU and memory may be higher, and it may have other ports open.", session.unreadCount, session.processes.count + session.unreadCount))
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
    @ViewBuilder
    private func leftover(_ leftover: AgentLeftover) -> some View {
        heading(leftoverTitle(leftover), leftoverOrigin(leftover, project: leftover.projectPath.map { model.agentName($0) }))
        facts([(localized("CPU, share of this Mac"), shareText(leftover.usage.cpuPercent, cores: model.snapshot.system.logicalCPUCount)), (localized("Memory"), memoryText(leftover.usage)),
               (localized("Open ports"), portList(leftover.listeners) ?? localized(leftover.processes.allSatisfy { $0.portAvailability == .available } ? "None" : "Some ports can't be read")), (localized("Processes"), String(leftover.processes.count))])
        note(localized("Amid can't tell whether you still need this. Dismiss hides it here, and it keeps running."))
        HStack {
            if leftover.processes.count == 1 { Button("Show process") { model.selectedProcess = leftover.processes[0] } }
            else {
                Menu("Show process") {
                    ForEach(leftover.processes) { process in
                        Button { model.selectedProcess = process } label: { Text(verbatim: processTitle(process) + " · " + bytes(process.memoryBytes)) }
                    }
                }.fixedSize()
            }
            Button("Dismiss") { model.dismissLeftover(leftover.id) }.help(localized("Hides it here until you quit Amid. It keeps running."))
        }
    }
    private func heading(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.title3.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
    private func note(_ text: String) -> some View { Text(verbatim: text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    private func facts(_ values: [(name: String, value: String)]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)], alignment: .leading, spacing: 10) {
            ForEach(values, id: \.name) { fact in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: fact.name).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: fact.value).font(.body.weight(.medium)).monospacedDigit().textSelection(.enabled)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}

private struct ProcessLine: View {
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

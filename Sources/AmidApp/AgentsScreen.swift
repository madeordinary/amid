import SwiftUI
import AmidCore

struct AgentsScreen: View {
    @Bindable var model: AppModel
    var body: some View {
        // Hidden: no live rows, like the other screens.
        let sessions = model.fullWindowVisible ? model.agents.sessions : []
        let leftovers = model.fullWindowVisible ? model.leftovers : []
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                KeepAwakeNote(keepAwake: model.keepAwake)
                if model.keepAwake.session != nil {
                    Text(verbatim: keepAwakeLimits(hasBattery: model.keepAwake.hasBattery, floor: model.settings.keepAwakeBatteryFloor))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                running(sessions)
                if !leftovers.isEmpty { leftRunning(leftovers) }
                if model.fullWindowVisible { memory(sessions) }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Running agents
    @ViewBuilder
    private func running(_ sessions: [AgentSession]) -> some View {
        if sessions.isEmpty, !model.readingsAreLive {
            EmptyState(title: localized("No current readings"), detail: localized("Amid can't tell which agents are running until monitoring goes on."), symbol: "pause.circle")
        } else if sessions.isEmpty {
            EmptyState(title: localized("No agents running"), detail: localized("Amid recognizes Claude Code, Codex, Antigravity, GitHub Copilot and opencode by their program file. An agent that runs inside Node.js, such as Gemini CLI, shows as Node.js in Applications."), symbol: Destination.agents.symbol)
        } else {
            let cores = model.snapshot.system.logicalCPUCount
            let all = ResourceGroup(id: "agents", name: "", processes: sessions.flatMap(\.processes))
            let selected = sessions.first { $0.id == model.selectedAgentID } ?? sessions[0]
            VStack(alignment: .leading, spacing: 12) {
                SectionHeading(title: model.readingsAreLive ? localizedFormat("%ld agents running", sessions.count) : localizedFormat("%ld agents when monitoring stopped", sessions.count),
                               subtitle: localizedFormat("%@ of this Mac's CPU and %@ of memory, across %@.", macShare(all.cpuPercent, cores: cores), memoryText(all), localizedFormat("%ld processes", all.processes.count)))
                VStack(spacing: 0) {
                    AgentColumns(name: { Text("Agent") }, running: Text("Running for"), cpu: Text("CPU (% of Mac)"), memory: Text("Memory"), processes: Text("Processes"), ports: Text("Ports it opened"))
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.vertical, 8).accessibilityHidden(true)
                    ForEach(sessions) { session in
                        Divider()
                        row(session, selected: session.id == selected.id, cores: cores)
                    }
                }.background(.background, in: RoundedRectangle(cornerRadius: 10)).clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
                inspector(selected, cores: cores)
            }
        }
    }
    private func row(_ session: AgentSession, selected: Bool, cores: Int) -> some View {
        let usage = session.usage, name = model.agentName(session.projectPath)
        let running = runningTime(since: session.startedAt, now: model.snapshot.timestamp), ports = portList(session.listeners)
        let cpu = macShare(usage.cpuPercent, cores: cores), memory = memoryText(usage)
        return Button { model.selectedAgentID = session.id } label: {
            AgentColumns(name: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: session.tool.title).font(.caption).foregroundStyle(.secondary)
                }
            }, running: Text(verbatim: running), cpu: Text(verbatim: cpu), memory: Text(verbatim: memory),
               processes: Text(verbatim: String(session.processes.count)), ports: Text(verbatim: ports ?? localized("None")))
                .font(.callout).padding(.vertical, 10)
                .background(selected ? AnyShapeStyle(.teal.opacity(0.14)) : AnyShapeStyle(.clear)).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: name + ", " + session.tool.title))
            .accessibilityValue(Text(verbatim: [localizedFormat("Running for %@", running), localizedFormat("CPU %@ of Mac", cpu), localizedFormat("Memory %@", memory),
                                                localizedFormat("%ld processes", session.processes.count), ports.map { localizedFormat("Ports %@", $0) } ?? localized("No ports opened")].joined(separator: ", ")))
            .accessibilityHint(localized("Shows its processes below"))
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
    private func inspector(_ session: AgentSession, cores: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionHeading(title: model.agentName(session.projectPath), subtitle: localizedFormat("%@, started %@", session.tool.title, momentText(session.startedAt)))
                Spacer()
                if let project = session.projectPath { Button("Show project") { model.openGroup(project, projects: true) } }
            }.padding(.bottom, 10)
            ForEach(session.outline) { row in
                Divider()
                ProcessLine(process: row.process, depth: row.depth, cores: cores) { model.selectedProcess = row.process }
            }
        }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
    }

    // MARK: Left running
    private func leftRunning(_ leftovers: [AgentLeftover]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: localized("Left running"), subtitle: localized("Started by an agent that has since ended. Amid can't tell whether you still need them."))
            ForEach(leftovers) { leftover in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: leftoverTitle(leftover)).font(.callout.weight(.semibold)).lineLimit(2)
                        Text(verbatim: memoryText(leftover.usage) + ". " + leftoverOrigin(leftover, project: leftover.projectPath.map { model.agentName($0) }))
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                    if leftover.processes.count == 1 { Button("Show process") { model.selectedProcess = leftover.processes[0] } }
                    else {
                        Menu("Show process") {
                            ForEach(leftover.processes) { process in
                                Button { model.selectedProcess = process } label: { Text(verbatim: processTitle(process) + " · " + bytes(process.memoryBytes)) }
                            }
                        }.fixedSize()
                    }
                    Button("Dismiss") { model.dismissLeftover(leftover.id) }.help(localized("Hides it here until you quit Amid. It keeps running."))
                }.padding(14).background(.background, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
            }
        }
    }

    // MARK: Memory
    @ViewBuilder
    private func memory(_ sessions: [AgentSession]) -> some View {
        let holders = MemoryHolder.largest(5, applications: model.applications, sessions: sessions)
        let physical = model.snapshot.system.memory.physical
        if !holders.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeading(title: localized("What's using memory"),
                               subtitle: physical.map { localizedFormat("The largest right now, out of %@. Each process is counted once.", bytes($0)) } ?? localized("The largest right now. Each process is counted once."))
                ForEach(holders) { holder in
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: model.holderName(holder)).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            if holder.isShared { Text("Not tied to one agent").font(.caption).foregroundStyle(.secondary) }
                            else if case .agents = holder.kind { Text("And everything they started").font(.caption).foregroundStyle(.secondary) }
                        }.frame(width: 220, alignment: .leading)
                        if let physical, physical > 0 {
                            GeometryReader { geometry in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(.quaternary)
                                    Capsule().fill(tint(holder)).frame(width: max(4, geometry.size.width * min(1, Double(holder.memoryBytes) / Double(physical))))
                                }
                            }.frame(height: 9).accessibilityHidden(true)
                        } else { Spacer() }
                        Text(verbatim: bytes(holder.memoryBytes)).font(.callout.monospacedDigit()).frame(width: 80, alignment: .trailing)
                    }.accessibilityElement(children: .combine)
                }
            }
        }
    }
    private func tint(_ holder: MemoryHolder) -> Color {
        if case .agents = holder.kind { return .teal }
        return holder.isShared ? .orange : .secondary
    }
}

/// One set of column widths for the header and every row.
private struct AgentColumns<Name: View>: View {
    @ViewBuilder let name: () -> Name
    let running: Text, cpu: Text, memory: Text, processes: Text, ports: Text
    var body: some View {
        HStack(spacing: 12) {
            name().frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
            running.lineLimit(1).minimumScaleFactor(0.8).frame(width: 96, alignment: .leading)
            cpu.monospacedDigit().frame(width: 104, alignment: .trailing)
            memory.monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(width: 78, alignment: .trailing)
            processes.monospacedDigit().frame(width: 68, alignment: .trailing)
            ports.monospacedDigit().lineLimit(2).frame(width: 116, alignment: .leading)
        }.padding(.horizontal, 14)
    }
}

private struct ProcessLine: View {
    let process: ProcessSample
    let depth: Int
    let cores: Int
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Text(verbatim: process.name).lineLimit(1).truncationMode(.middle)
                if let ports = portList(process.endpoints) { Text(verbatim: localizedFormat("port %@", ports)).foregroundStyle(.secondary) }
                Spacer()
                Text(verbatim: macShare(process.cpuPercent, cores: cores)).monospacedDigit().frame(width: 80, alignment: .trailing)
                Text(verbatim: bytes(process.memoryBytes)).monospacedDigit().frame(width: 80, alignment: .trailing)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
            }.font(.callout).padding(.leading, CGFloat(min(depth, 6)) * 18).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint(localized("Open process details"))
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

/// The main window's control: the current end time, with the choices behind it.
struct KeepAwakeMenu: View {
    @Bindable var model: AppModel
    private var limits: String { keepAwakeLimits(hasBattery: model.keepAwake.hasBattery, floor: model.settings.keepAwakeBatteryFloor) }
    var body: some View {
        Menu {
            KeepAwakeChoices(model: model)
            if model.keepAwake.session != nil { Divider(); Button("Turn off") { model.keepAwake.stop() } }
        } label: {
            Label { Text(verbatim: model.keepAwake.endsAt.map { awakeUntilText($0) } ?? localized("Keep awake")) } icon: { Image(systemName: "cup.and.saucer") }.labelStyle(.titleAndIcon)
        }.fixedSize().disabled(model.settingsLoading)
            .help(limits).accessibilityHint(Text(verbatim: limits))
    }
}
struct KeepAwakeChoices: View {
    @Bindable var model: AppModel
    var body: some View {
        ForEach(KeepAwakeChoice.allCases) { choice in
            Toggle(isOn: Binding(get: { model.keepAwake.choice == choice }, set: { chosen in if chosen { model.startKeepAwake(choice) } else { model.keepAwake.stop() } })) { Text(verbatim: choice.title) }
        }
    }
}
/// The menu panel's section.
struct KeepAwakeSection: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("KEEP AWAKE").font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(.secondary)
                    if let end = model.keepAwake.endsAt {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(verbatim: localizedFormat("Until %@, %@ left", end.formatted(date: .omitted, time: .shortened), durationText(end.timeIntervalSince(context.date))))
                                .font(.callout.weight(.semibold))
                        }
                    }
                }.accessibilityElement(children: .combine)
                Spacer()
                if model.keepAwake.session != nil { Button("Turn off") { model.keepAwake.stop() }.controlSize(.small) }
            }
            HStack(spacing: 6) { KeepAwakeChoices(model: model) }.toggleStyle(.button).controlSize(.small).disabled(model.settingsLoading)
            KeepAwakeNote(keepAwake: model.keepAwake)
            Text(verbatim: keepAwakeLimits(hasBattery: model.keepAwake.hasBattery, floor: model.settings.keepAwakeBatteryFloor))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

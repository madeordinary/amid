import SwiftUI
import AppKit
import AmidCore

struct MenuPanel: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 0
    private func open(_ destination: Destination) {
        model.destination = destination
        showWindow()
    }
    private func showWindow() {
        DockPresenceController.showMainWindow(openWindow)
        dismiss()
    }
    var body: some View {
        if model.menuPanelVisible { content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 } }
        else { Color.clear.frame(width: 380, height: height) } // Same size, so it does not jump when it opens again.
    }
    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Amid", systemImage: "circle.hexagongrid.fill").font(.headline).foregroundStyle(.teal)
                Spacer()
                Text(verbatim: model.statusTitle).font(.caption).foregroundStyle(.secondary)
            }
            if model.settingsUnknown { EmptyView() } // The notice below says why, with the way out.
            else if model.settings.retention == nil {
                Text("Choose your local history preference to begin.").font(.callout)
                Button("Choose…") { open(.overview) }
            } else {
                let system = model.snapshot.system
                let cores = system.logicalCPUCount
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        tile(title: localized("CPU"), value: percent(system.cpuPercent), detail: localizedFormat("of %ld cores", cores))
                        tile(title: localized("Memory used"), value: bytes(system.memory.used), detail: localizedFormat("of %@", bytes(system.memory.physical)))
                    }
                    GridRow {
                        tile(title: localized("Swap"), value: bytes(system.memory.swapUsed), detail: localized("moved to disk"))
                        tile(title: localized("Startup disk"), value: bytes(system.volumes.first(where: \.isStartup)?.available), detail: localized("free"))
                    }
                }
                StatusBadge.pressure(system.memory.pressure, availability: model.snapshot.availability)
                Divider()
                if model.agents.sessions.isEmpty {
                    let busiest = Self.busiest(model.applications, count: 3)
                    list(title: localized("BUSIEST NOW"), groups: busiest) { macShare($0.cpuPercent, cores: cores) }
                } else { agents(model.agents.sessions, cores: cores) }
                leftRunning
                Divider()
                KeepAwakeSection(model: model)
                Divider()
                largest
                HStack(spacing: 8) {
                    chip(localizedFormat("%ld projects", model.projects.count), symbol: "folder") { open(.projects) }
                    chip(localizedFormat("%ld listeners", OverviewPresentation.listenerCount(model.snapshot.processes)), symbol: "network") { open(.ports) }
                    chip(localizedFormat("%ld alerts", model.openAlertCount), symbol: "bell") { open(.alerts) }
                }
            }
            StoreErrorNotice(model: model)
            if let error = model.error {
                HStack {
                    Notice(title: localized("Something needs attention"), detail: error, symbol: "exclamationmark.circle")
                    Button("Dismiss") { model.dismissError() }
                }
            }
            if let offer = model.updateOffer {
                HStack {
                    Label(UpdateDisclosure.status(.available(version: offer.version, build: offer.build)), systemImage: "arrow.down.circle").font(.callout)
                    Spacer()
                    Button("Install…") { model.installUpdate() }
                }
            }
            HStack {
                Button("Open Amid") { open(model.destination) }.buttonStyle(.borderedProminent).keyboardShortcut("o")
                Spacer()
                Button(model.paused ? localized("Resume") : localized("Pause")) { model.togglePause() }.disabled(model.settings.retention == nil || model.settingsLocked)
                Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
        }.padding(18).frame(width: 380)
    }
    /// The busiest agents, with the rest one click away.
    private func agents(_ sessions: [AgentSession], cores: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: localizedFormat("%ld agents", sessions.count).localizedUppercase).font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(.secondary)
            ForEach(Self.busiest(sessions, count: 4)) { session in
                let usage = session.usage
                Button { model.openAgent(session.id); showWindow() } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: model.agentName(session.projectPath)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: session.tool.title).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                        Spacer()
                        Text(verbatim: macShare(usage.cpuPercent, cores: cores)).monospacedDigit().frame(width: 54, alignment: .trailing)
                        Text(verbatim: memoryText(usage)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(width: 78, alignment: .trailing)
                    }.font(.callout).padding(.vertical, 2).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint(localized("Open agent details"))
            }
            if sessions.count > 4 { Button(localizedFormat("All %ld agents", sessions.count)) { open(.agents) }.buttonStyle(.link).font(.callout) }
        }
    }
    static func busiest(_ sessions: [AgentSession], count: Int) -> [AgentSession] {
        let measured = sessions.map { (session: $0, cpu: $0.usage.cpuPercent ?? -1) }
        return measured.sorted { ($1.cpu, $0.session.id) < ($0.cpu, $1.session.id) }.prefix(count).map(\.session)
    }
    @ViewBuilder
    private var leftRunning: some View {
        let leftovers = model.leftovers
        if let first = leftovers.first {
            Button { open(.agents) } label: {
                Label { Text(verbatim: leftovers.count == 1 ? localizedFormat("Left running: %@", leftoverTitle(first)) : localizedFormat("Left running by %ld agents", leftovers.count)) } icon: { Image(systemName: "hourglass") }
                    .font(.callout).lineLimit(1).truncationMode(.middle)
            }.buttonStyle(.link)
        }
    }
    private var largest: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("LARGEST NOW").font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(.secondary)
            ForEach(MemoryHolder.largest(3, applications: model.applications, sessions: model.agents.sessions)) { holder in
                Button {
                    if let id = holder.applicationID { model.openGroup(id, projects: false) } else { model.openAgent(nil) }
                    showWindow()
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: model.holderName(holder)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(verbatim: bytes(holder.memoryBytes)).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                    }.font(.callout).padding(.vertical, 2).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            }
            if model.applications.isEmpty { Text("Waiting for the first sample.").font(.caption).foregroundStyle(.secondary) }
        }
    }
    /// Top groups by CPU across every application group; groups without a CPU reading are not ranked.
    static func busiest(_ groups: [ResourceGroup], count: Int) -> [ResourceGroup] {
        var measured: [(group: ResourceGroup, cpu: Double)] = []
        for group in groups { if let cpu = group.cpuPercent { measured.append((group, cpu)) } }
        measured.sort { (lhs, rhs) -> Bool in lhs.cpu == rhs.cpu ? lhs.group.id < rhs.group.id : lhs.cpu > rhs.cpu }
        return measured.prefix(count).map(\.group)
    }
    private func tile(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.title3.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(verbatim: detail).font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
    @ViewBuilder
    private func list(title: String, groups: [ResourceGroup], value: @escaping (ResourceGroup) -> String) -> some View {
        Text(verbatim: title).font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(.secondary)
        ForEach(groups) { group in
            Button {
                model.openGroup(group.id, projects: false)
                showWindow()
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: model.displayName(group.id, fallback: group.name)).lineLimit(1).truncationMode(.middle)
                    KindBadge(kind: group.kind)
                    Spacer()
                    Text(verbatim: value(group)).monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                }.font(.callout).padding(.vertical, 2).contentShape(Rectangle())
            }.buttonStyle(.plain).help(localized("Open application details"))
                .accessibilityHint(localized("Open application details"))
        }
        if groups.isEmpty { Text("Waiting for the first sample.").font(.caption).foregroundStyle(.secondary) }
    }
    private func chip(_ text: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
                .font(.caption).lineLimit(1)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: Capsule())
        }.buttonStyle(.plain)
    }
}

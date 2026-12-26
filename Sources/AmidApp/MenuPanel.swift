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
            if model.settingsUnknown { EmptyView() } // The notice below says why, with the way out.
            else if model.settings.retention == nil {
                Text("Choose your local history preference to begin.").font(.callout)
                Button("Choose…") { open(.overview) }
            } else {
                let system = model.snapshot.system
                let cores = system.logicalCPUCount
                let rows = model.agentRows
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: title(rows.count)).font(.headline)
                        Spacer()
                        if !rows.isEmpty { Text("CPU and memory").font(.caption).foregroundStyle(.secondary) }
                    }.padding(.bottom, 2)
                    if rows.isEmpty { busiest(Self.busiest(model.applications, count: 3), cores: cores) } else { agents(rows, cores: cores) }
                    leftRunning
                }
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    tile(title: localized("CPU"), value: percent(system.cpuPercent), detail: localizedFormat("of %ld cores", cores))
                    tile(title: localized("Memory used"), value: bytes(system.memory.used), detail: pressure(system.memory))
                    tile(title: localized("Startup disk"), value: bytes(system.volumes.first(where: \.isStartup)?.available), detail: localized("free"))
                }
                largest
                HStack(spacing: 8) {
                    chip(localizedFormat("%ld projects", model.projects.count), symbol: "folder") { open(.projects) }
                    chip(localizedFormat("%ld ports", OverviewPresentation.listenerCount(model.snapshot.processes)), symbol: "network") { open(.ports) }
                    chip(localizedFormat("%ld alerts", model.openAlertCount), symbol: "bell") { open(.alerts) }
                }
                Divider()
                KeepAwakeSection(model: model)
                Divider()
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
    private func title(_ count: Int) -> String {
        if count > 0 { return agentsCount(count, live: model.readingsAreLive) }
        return model.readingsAreLive ? localized("No agents running") : model.statusTitle
    }
    private func pressure(_ memory: MemorySnapshot) -> String {
        [localizedFormat("%@ pressure", memoryPressureLabel(memory.pressure, availability: model.snapshot.availability)), memory.swapUsed.map { localizedFormat("%@ swap", bytes($0)) }].compactMap { $0 }.joined(separator: "\n")
    }
    /// The busiest agents, with the rest one click away.
    @ViewBuilder
    private func agents(_ rows: [AgentRow], cores: Int) -> some View {
        ForEach(AgentRow.busiest(rows).prefix(5)) { row in
            Button { model.openAgent(row.id); showWindow() } label: {
                HStack(spacing: 6) {
                    Text(verbatim: row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    Text(verbatim: row.quiet.map { localizedFormat("quiet %@", $0) } ?? row.session.folder ?? row.session.tool.title).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(verbatim: row.cpu(cores: cores)).monospacedDigit().frame(width: 50, alignment: .trailing)
                    Text(verbatim: row.memory).monospacedDigit().fixedSize().frame(minWidth: 68, alignment: .trailing)
                }.font(.callout).padding(.vertical, 3).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint(localized("Open agent details"))
        }
        if rows.count > 5 { Button(localizedFormat("All %ld agents", rows.count)) { open(.agents) }.buttonStyle(.link).font(.callout) }
    }
    @ViewBuilder
    private var leftRunning: some View {
        let leftovers = model.leftovers
        if let first = leftovers.first {
            Button { model.openAgent(first.id); showWindow() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass").foregroundStyle(.orange).accessibilityHidden(true)
                    Text(verbatim: leftovers.count == 1 ? localizedFormat("Left running: %@", leftoverTitle(first)) : localizedFormat("Left running by %ld agents", leftovers.count)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if leftovers.count == 1 { Text(verbatim: memoryText(first.usage)).monospacedDigit() }
                }.font(.callout).padding(.horizontal, 10).padding(.vertical, 7).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).padding(.top, 4)
        }
    }
    @ViewBuilder
    private var largest: some View {
        if let holder = MemoryHolder.largest(1, applications: model.applications, sessions: model.agents.sessions).first {
            Button {
                if let id = holder.applicationID { model.openGroup(id, projects: false) } else { model.openAgent(nil) }
                showWindow()
            } label: {
                HStack(spacing: 6) {
                    Text("Largest in memory").foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(verbatim: localizedFormat("%@, %@", model.holderName(holder), bytes(holder.memoryBytes))).lineLimit(1).truncationMode(.middle)
                }.font(.callout).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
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
    private func busiest(_ groups: [ResourceGroup], cores: Int) -> some View {
        ForEach(groups) { group in
            Button { model.openGroup(group.id, projects: false); showWindow() } label: {
                HStack(spacing: 6) {
                    AppIcon(id: group.id, kind: group.kind)
                    Text(verbatim: model.displayName(group.id, fallback: group.name)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(verbatim: macShare(group.cpuPercent, cores: cores)).monospacedDigit()
                }.font(.callout).padding(.vertical, 2).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint(localized("Open application details"))
        }
        if groups.isEmpty, model.awaitingFirstSample { Text("Waiting for the first sample.").font(.caption).foregroundStyle(.secondary) }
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

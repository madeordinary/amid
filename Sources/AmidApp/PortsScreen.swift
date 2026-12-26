import SwiftUI
import AmidCore

/// One listener per process and port. IPv4 and IPv6 sockets on the same port share a row, and each keeps
/// its own family, address and scope (M-06); identity stays the process, never the port number.
struct PortRow: Identifiable {
    let process: ProcessSample
    let port: UInt16
    let endpoints: [Endpoint]
    /// Who started it, as far as Amid saw.
    let origin: String?
    let leftRunning: Bool
    var id: String { process.id + ":" + String(port) }
    var reachable: Bool { endpoints.contains { $0.scope != "Loopback" } }
}
/// The ports of one project, those of no project, or those of macOS, apps and the agents themselves.
struct PortSection: Identifiable {
    enum Kind: Hashable { case project(String), none, system }
    let kind: Kind
    let title: String
    let rows: [PortRow]
    var id: Kind { kind }
    /// Closed so it doesn't bury the servers. A search looks everywhere, and with no servers this is all there is to see.
    func folds(among sections: [PortSection], search: String) -> Bool { kind == .system && search.isEmpty && sections.count > 1 }
}
enum PortFilter: CaseIterable {
    case all, leftRunning, reachable
    var title: String {
        switch self {
        case .all: localized("All")
        case .leftRunning: localized("Left running")
        case .reachable: localized("Reachable by others")
        }
    }
}

/// The port a tool opens for itself, not for something it was asked to run.
func isAgent(_ process: ProcessSample) -> Bool { AgentTool(runtime: process.runtime) != nil }

extension AppModel {
    func portRows(_ processes: [ProcessSample]) -> [PortRow] {
        processes.flatMap { process -> [PortRow] in
            guard !process.endpoints.isEmpty else { return [] }
            let origin = isAgent(process) ? localizedFormat("The agent's own port, in %@", agentName(process.projectPath))
                : session(holding: process).map { localizedFormat("Started by %@", agentPlace($0)) } ?? leftover(holding: process).map { leftoverOrigin($0, project: nil) }
            let left = leftovers.contains { $0.processes.contains { $0.identity == process.identity } }
            return Dictionary(grouping: process.endpoints, by: \.port).map { PortRow(process: process, port: $0, endpoints: $1.sorted { $0.family < $1.family }, origin: origin, leftRunning: left) }
        }.sorted { ($0.port, $0.id) < ($1.port, $1.id) }
    }
    /// By project, then what belongs to none, then macOS, apps and the agents themselves: nobody goes there to find a server.
    /// Something an agent started is never among the last.
    func portSections(search: String = "", filter: PortFilter = .all) -> [PortSection] {
        var rows: [PortSection.Kind: [PortRow]] = [:]
        for row in portRows(snapshot.processes) {
            let kind: PortSection.Kind = if isAgent(row.process) { .system }
                else if let project = row.process.projectPath { .project(project) }
                else if row.origin == nil, [.app, .system].contains(GroupKind.of(applicationID: row.process.applicationID, runtime: row.process.runtime)) { .system }
                else { .none }
            let shown = switch filter { case .all: true; case .leftRunning: row.leftRunning; case .reachable: row.reachable }
            guard shown, found(search, in: [String(row.port), row.process.name, row.origin ?? "", row.process.projectPath.map(agentName) ?? ""]) else { continue }
            rows[kind, default: []].append(row)
        }
        func title(_ kind: PortSection.Kind) -> String { switch kind { case .project(let path): agentName(path); case .none: agentName(nil); case .system: localized("macOS, apps and the agents themselves") } }
        func place(_ kind: PortSection.Kind) -> Int { switch kind { case .project: 0; case .none: 1; case .system: 2 } }
        return rows.map { PortSection(kind: $0, title: title($0), rows: $1) }
            .sorted { (place($0.kind), $0.title.lowercased(), $0.rows[0].id) < (place($1.kind), $1.title.lowercased(), $1.rows[0].id) }
    }
    /// "9 ports in use. Other devices may be able to reach 3 of them."
    var portsSummary: String {
        let rows = portRows(snapshot.processes), all = Set(rows.map(\.port)).count, reachable = Set(rows.filter(\.reachable).map(\.port)).count
        return localizedFormat("%ld ports in use.", all) + (reachable == 0 ? "" : " " + localizedFormat("Other devices may be able to reach %ld of them.", reachable))
    }
}

struct PortsScreen: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var filter = PortFilter.all
    @State private var selected: String?
    @State private var showsSystem = false
    var body: some View {
        // Hidden: no live rows, like the other screens.
        let sections = model.fullWindowVisible ? model.portSections(search: search, filter: filter) : []
        let rows = sections.flatMap(\.rows)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SearchField(prompt: localized("Search a port, project, agent or process"), text: $search, request: model.searchRequest)
                Picker("Show", selection: $filter) { ForEach(PortFilter.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if !model.fullWindowVisible { Spacer(minLength: 0) }
            else if rows.isEmpty {
                let searching = !search.trimmingCharacters(in: .whitespaces).isEmpty
                EmptyState(title: searching || filter != .all ? localized("No matches") : localized("No open ports found"),
                           detail: UInt16(search.trimmingCharacters(in: .whitespaces)) != nil ? localized("Amid sees nothing on that port. A program macOS keeps private, or a container, could still be using it.")
                               : localized("Amid can't see ports inside containers, or those of processes macOS keeps private."), symbol: "network.slash").frame(maxHeight: .infinity)
            } else {
                List(selection: $selected) {
                    ForEach(sections) { section in
                        let folds = section.folds(among: sections, search: search)
                        Section {
                            if !folds || showsSystem { ForEach(section.rows) { line($0) } }
                        } header: { header(section, folds: folds) }
                    }
                }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
                    // Return opens what a click on the name opens.
                    .contextMenu(forSelectionType: String.self) { ids in
                        if let row = rows.first(where: { ids.contains($0.id) }) { Button("Show process") { model.selectedProcess = row.process } }
                    } primaryAction: { ids in model.selectedProcess = rows.first { ids.contains($0.id) }?.process }
            }
            let processes = model.fullWindowVisible ? model.snapshot.processes : []
            Text(verbatim: localizedFormat("Amid can read the ports of %ld of %ld processes. It never connects to one. Open sends the address to your browser.", processes.count { $0.portAvailability == .available }, processes.count))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(24)
    }
    private func header(_ section: PortSection, folds: Bool) -> some View {
        HStack(spacing: 10) {
            if case .project(let path) = section.kind {
                Button { model.openGroup(path, projects: true) } label: { Text(verbatim: section.title).font(.headline).foregroundStyle(.primary) }.buttonStyle(.plain).help("Show project")
            } else { Text(verbatim: section.title).font(.headline).foregroundStyle(.primary) }
            if folds {
                Text(verbatim: localizedFormat("%ld ports", Set(section.rows.map(\.port)).count)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(showsSystem ? "Hide" : "Show") { showsSystem.toggle() }.controlSize(.small)
            }
        }.padding(.vertical, 4)
    }
    private func line(_ row: PortRow) -> some View {
        HStack(spacing: 14) {
            Button { model.selectedProcess = row.process } label: {
                HStack(spacing: 14) {
                    Text(verbatim: String(row.port)).font(.body.weight(.semibold)).monospacedDigit().frame(width: 56, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.process.name).lineLimit(1).truncationMode(.middle)
                        if let origin = row.origin { Text(verbatim: origin).font(.caption).foregroundStyle(row.leftRunning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(2) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: reachText(row.endpoints) ?? "").font(.callout).foregroundStyle(row.reachable ? .primary : .secondary).lineLimit(1).frame(width: 170, alignment: .leading)
                        .help(Text(verbatim: row.endpoints.map { "\($0.family) \($0.address)" }.joined(separator: "\n")))
                    Text(verbatim: row.process.memoryBytes == nil ? "—" : bytes(row.process.memoryBytes)).monospacedDigit().frame(width: 72, alignment: .trailing)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("Open process details").accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            ServerActions(model: model, process: row.process, port: row.port).frame(width: 168, alignment: .trailing)
        }.padding(.vertical, 4)
    }
}

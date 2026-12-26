import SwiftUI
import UniformTypeIdentifiers
import AmidCore

/// One project folder: the agents in it, its servers, what was left behind, and everything else that runs there.
struct ProjectRow: Identifiable {
    struct Left: Identifiable { let leftover: AgentLeftover; let process: ProcessSample; var id: String { process.id } }
    let group: ResourceGroup
    let name: String
    let agents: [AgentRow]
    let left: [Left]
    let servers: [PortRow]
    let others: [ProcessSample]
    let cpuSort: Double
    let memorySort: UInt64
    var id: String { group.id }
    /// "2 agents · Ports 3000 · 5173"
    var summary: String {
        let ports = Set(group.processes.filter { !isAgent($0) }.flatMap(\.endpoints).map(\.port)).sorted().map(String.init)
        return [agents.isEmpty ? localized("No agents") : localizedFormat("%ld agents", agents.count),
                ports.isEmpty ? nil : localizedFormat(ports.count == 1 ? "Port %@" : "Ports %@", ports.joined(separator: " · "))].compactMap { $0 }.joined(separator: " · ")
    }
    func matches(_ search: String) -> Bool { found(search, in: [name, id] + agents.map(\.place) + group.processes.flatMap { [$0.name] + $0.endpoints.map { String($0.port) } }) }
}

extension AppModel {
    var projectRows: [ProjectRow] {
        let agents = agentRows, leftovers = leftovers
        return projects.map { group in
            let here = agents.filter { $0.session.projectPath == group.id }
            let left = leftovers.flatMap { leftover in leftover.processes.filter { $0.projectPath == group.id }.map { ProjectRow.Left(leftover: leftover, process: $0) } }
            let named = Set(here.map(\.session.root.identity) + left.map(\.process.identity)), rest = group.processes.filter { !named.contains($0.identity) }
            return ProjectRow(group: group, name: agentName(group.id), agents: here, left: left, servers: portRows(rest),
                              others: rest.filter(\.endpoints.isEmpty).sorted { ($1.cpuPercent ?? -1, $0.id) < ($0.cpuPercent ?? -1, $1.id) },
                              cpuSort: group.cpuPercent ?? -1, memorySort: group.memoryBytes ?? 0)
        }
    }
    /// "6 projects with something running. 3 processes were left behind."
    var projectsSummary: String {
        let left = projectRows.reduce(0) { $0 + $1.left.count }
        return localizedFormat("%ld projects with something running.", projects.count) + (left == 0 ? "" : " " + localizedFormat("%ld processes were left behind.", left))
    }
    /// The whole disk is never a project: everything would belong to it.
    func addProjectFolder(_ folder: Result<URL, any Error>) {
        switch folder {
        case .success(let url):
            let path = url.resolvingSymlinksInPath().path
            guard path != "/", !settings.projectBoundaries.contains(path) else { return }
            change { $0.projectBoundaries.append(path) }
        case .failure(let failure): error = failure.localizedDescription
        }
    }
}

struct ProjectsScreen: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\ProjectRow.cpuSort, order: .reverse)]
    @State private var addsFolder = false
    var body: some View {
        // Hidden: no live rows, like the other screens.
        let all = model.fullWindowVisible ? model.projectRows : []
        // Ties break on the folder, so equal rows don't swap places every sample.
        let rows = all.filter { $0.matches(search) }.sorted(using: sortOrder + [KeyPathComparator(\.id)])
        GeometryReader { geometry in
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    SearchField(prompt: localized("Search projects, agents or ports"), text: $search, request: model.searchRequest)
                    if !model.fullWindowVisible { Spacer(minLength: 0) }
                    else if rows.isEmpty {
                        EmptyState(title: localized(all.isEmpty ? "No projects yet" : "No matches"), detail: localized(all.isEmpty ? "Amid finds projects from the folder each process works in, when macOS lets it see that folder." : "No project matches this search."), symbol: "folder.badge.questionmark").frame(maxHeight: .infinity)
                    } else { list(rows) }
                    footer(all)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if let row = rows.first(where: { $0.id == model.selectedGroupID }) ?? rows.first {
                    // Its own identity per project, so a question asked about one never opens over another.
                    ProjectDetails(model: model, row: row).id(row.id).frame(width: min(460, max(320, geometry.size.width * 0.46)))
                }
            }
        }.padding(24)
            .onChange(of: rows.map(\.id), initial: true) { _, ids in
                // Chosen once, so the details don't jump to another project when the order changes.
                if let first = ids.first, !ids.contains(model.selectedGroupID ?? "") { model.selectedGroupID = first }
            }
            .onChange(of: model.groupNavigationRevision) { search = "" }
            .fileImporter(isPresented: $addsFolder, allowedContentTypes: [.folder]) { model.addProjectFolder($0) }
    }
    private func list(_ rows: [ProjectRow]) -> some View {
        let cores = model.snapshot.system.logicalCPUCount
        return Table(rows, selection: Binding(get: { model.selectedGroupID }, set: { if let id = $0 { model.selectedGroupID = id } }), sortOrder: $sortOrder) {
            TableColumn("Project", value: \.name) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: row.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        if !row.left.isEmpty { Image(systemName: "hourglass").font(.caption).foregroundStyle(.orange).accessibilityLabel("Left running").help("Something was left running here") }
                    }
                    Text(verbatim: row.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }.padding(.vertical, 3).help(Text(verbatim: row.id))
            }.width(min: 130, ideal: 170)
            TableColumn("CPU", value: \.cpuSort) { row in Text(verbatim: shareText(row.group.cpuPercent, cores: cores)).monospacedDigit().help(Text(verbatim: coresText(row.group.cpuPercent))) }.width(min: 56, ideal: 62)
            TableColumn("Memory", value: \.memorySort) { row in Text(verbatim: memoryText(row.group)).monospacedDigit().lineLimit(1) }.width(min: 62, ideal: 70)
        }.frame(minHeight: 120, maxHeight: .infinity)
    }
    @ViewBuilder
    private func footer(_ rows: [ProjectRow]) -> some View {
        let quiet = model.settings.projectBoundaries.filter { path in !rows.contains { $0.id == path } }
        if model.fullWindowVisible, !quiet.isEmpty {
            Text(verbatim: localizedFormat("Added, with nothing running in it now: %@", quiet.map(model.agentName).formatted(.list(type: .and)))).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        Button("Add a project folder…") { addsFolder = true }.disabled(model.settingsLocked)
            .help("For a folder that Amid doesn't find by itself, or that it groups too broadly. Amid doesn't open the files in it.")
    }
}

private struct ProjectDetails: View {
    @Bindable var model: AppModel
    let row: ProjectRow
    @State private var showsOthers = false
    @State private var renames = false
    @State private var newName = ""
    @State private var pendingDeletion: PendingHistoryDeletion?
    var body: some View {
        let cores = model.snapshot.system.logicalCPUCount, added = model.settings.projectBoundaries.contains(row.id)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 8) {
                DetailHeading(title: row.name, subtitle: (row.id as NSString).abbreviatingWithTildeInPath)
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    Button("History") { model.historyEntity = "project:" + row.id; model.destination = .history }
                    menu(added)
                }.fixedSize()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Facts(values: [(localized("CPU, share of this Mac"), shareText(row.group.cpuPercent, cores: cores)), (localized("Memory"), memoryText(row.group)),
                                   (localized("Processes"), row.group.unread ? localizedFormat("%ld, some unread", row.group.processes.count) : String(row.group.processes.count)),
                                   (localized("Found by"), localized(added ? "The folder you added" : "Its project files"))])
                    if !row.left.isEmpty { left }
                    if !row.agents.isEmpty { section("Agents working here") { ForEach(row.agents) { agent($0, cores: cores) } } }
                    if !row.servers.isEmpty { section("Servers") { ForEach(row.servers) { server($0) } } }
                    if !row.others.isEmpty { others(cores) }
                    if !row.agents.isEmpty { DetailNote(localized("An agent's numbers include the servers and tools it started. The totals above count each process once.")) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.detailPanel()
            .confirmsHistoryDeletion($pendingDeletion, model: model)
            .alert("Rename this project", isPresented: $renames) {
                TextField("Name", text: $newName)
                Button("Save") { model.setAlias(row.id, value: newName) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Only the name in Amid changes. Leave it empty to use the folder's own name.") }
    }
    private func menu(_ added: Bool) -> some View {
        Menu {
            Button("Rename…") { newName = row.name; renames = true }.disabled(model.settingsLocked)
            Toggle("Exclude from saved history", isOn: Binding(get: { model.settings.excludedProjects.contains(row.id) }, set: { excluded in
                Task { pendingDeletion = await model.changeOrAsk(AppModel.exclusion(row.id, projects: true, excluded: excluded)) }
            })).disabled(model.settingsLocked)
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.id)]) }
            if added { Button("Remove the added folder") { model.change { $0.projectBoundaries.removeAll { $0 == row.id } } }.disabled(model.settingsLocked) }
        } label: { Text(verbatim: "•••").accessibilityLabel("More for this project") }.menuStyle(.button).menuIndicator(.hidden)
    }
    private func section(_ title: LocalizedStringKey, @ViewBuilder _ lines: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) { Text(title).font(.headline).padding(.bottom, 4); lines() }
    }
    private var left: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Left running", systemImage: "hourglass").font(.headline)
                Spacer()
                Button("Clean up…") { model.openAgent(row.left[0].leftover.id) }.controlSize(.small)
            }
            ForEach(row.left) { left in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: processTitle(left.process)).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: leftoverOrigin(left.leftover, project: nil)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Text(verbatim: left.process.memoryBytes == nil ? "—" : bytes(left.process.memoryBytes)).font(.callout).monospacedDigit()
                }.accessibilityElement(children: .combine)
            }
        }.padding(12).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.orange.opacity(0.35)))
    }
    private func agent(_ agent: AgentRow, cores: Int) -> some View {
        Button { model.openAgent(agent.id) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: agent.place).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: agent.quiet.map { localizedFormat("Running %@, quiet %@", durationText(agent.age), $0) } ?? localizedFormat("Running %@", durationText(agent.age))).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(verbatim: agent.cpu(cores: cores) + " · " + agent.memory).monospacedDigit().lineLimit(1)
            }.font(.callout).padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain).help("Show agent").accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }
    private func server(_ server: PortRow) -> some View {
        HStack(spacing: 10) {
            Button { model.selectedProcess = server.process } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: localizedFormat("%@ on port %@", server.process.name, String(server.port))).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    let about = [server.origin, server.reachable ? reachText(server.endpoints) : nil].compactMap { $0 }
                    if !about.isEmpty { Text(verbatim: about.joined(separator: ". ")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Open process details").accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            Text(verbatim: server.process.memoryBytes == nil ? "—" : bytes(server.process.memoryBytes)).monospacedDigit()
            ServerActions(model: model, process: server.process, port: server.port, copies: false)
        }.font(.callout).padding(.vertical, 6)
    }
    private func others(_ cores: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: localizedFormat("%ld other processes, such as shells and build tools", row.others.count)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(showsOthers ? "Hide" : "Show") { showsOthers.toggle() }.controlSize(.small)
            }.font(.callout)
            if showsOthers {
                LazyVStack(spacing: 0) {
                    ForEach(row.others) { process in
                        ProcessLine(process: process, depth: 0, cores: cores) { model.selectedProcess = process }
                        Divider()
                    }
                }
            }
        }
    }
}

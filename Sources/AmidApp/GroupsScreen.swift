import SwiftUI
import AmidCore

/// Sortable display row; nil measurements sort below every reading and still display as unavailable.
struct GroupRow: Identifiable {
    let group: ResourceGroup
    let name: String
    let kind: GroupKind
    let cpu: Double?
    let memory: UInt64?
    let memoryMethod: MemoryMethod
    let partial: Bool
    /// Unknown sorts below every reading (−1), never as zero.
    var cpuSort: Double { cpu ?? -1 }
    var memorySort: Int64 { memory.map { Int64(clamping: $0) } ?? -1 }
    let processCount: Int
    var id: String { group.id }
}

struct GroupsScreen: View {
    @Bindable var model: AppModel
    let projects: Bool
    @State private var search = ""
    @State private var kindFilter: GroupKind?
    @State private var sortOrder = [KeyPathComparator(\GroupRow.cpuSort, order: .reverse)]
    private var rows: [GroupRow] {
        // Hidden: no live rows, so the window isn't redrawn and re-sorted every sample. @State survives.
        guard model.fullWindowVisible else { return [] }
        let source = projects ? model.projects : model.applications
        var result: [GroupRow] = []
        result.reserveCapacity(source.count)
        for group in source {
            let kind = projects ? GroupKind.developer : group.kind
            if let kindFilter, !projects, kind != kindFilter { continue }
            let name = projects ? model.alias(group.id, fallback: group.name) : model.displayName(group.id, fallback: group.name)
            if !search.isEmpty {
                let matches = name.localizedCaseInsensitiveContains(search) || group.name.localizedCaseInsensitiveContains(search) ||
                    group.processes.contains { $0.name.localizedCaseInsensitiveContains(search) || $0.endpoints.contains { String($0.port).contains(search) } }
                if !matches { continue }
            }
            result.append(GroupRow(group: group, name: name, kind: kind, cpu: group.cpuPercent, memory: group.memoryBytes,
                                   memoryMethod: group.memoryMethod, partial: group.unread, processCount: group.processes.count))
        }
        // Ties break on the stable ID, so equal rows don't swap places every sample.
        return result.sorted { lhs, rhs in
            for comparator in sortOrder {
                let order = comparator.compare(lhs, rhs)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return lhs.id < rhs.id
        }
    }
    var body: some View {
        let rows = rows
        let cores = ProcessInfo.processInfo.processorCount
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SearchField(prompt: projects ? localized("Search projects or ports") : localized("Search applications or processes"), text: $search, request: model.searchRequest)
                if !projects {
                    Picker("Kind", selection: $kindFilter) {
                        Text("All").tag(GroupKind?.none)
                        ForEach(GroupKind.allCases) { kind in Text(verbatim: kind.filterTitle).tag(GroupKind?.some(kind)) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityLabel("Kind filter")
                }
                Text(localizedFormat("%ld shown", rows.count)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if rows.isEmpty {
                let filtered = !search.isEmpty || kindFilter != nil
                EmptyState(title: filtered ? localized("No matches") : projects ? localized("No projects yet") : localized("Nothing to show yet"),
                           detail: projects ? localized("Amid finds projects from the folder each process works in, when macOS lets it see that folder. You can add a folder in Settings.")
                               : localized("Apps appear after the first measurement. Amid can't show processes that macOS keeps private."), symbol: projects ? "folder.badge.questionmark" : "app.dashed")
            } else {
                Table(rows, selection: $model.selectedGroupID, sortOrder: $sortOrder) {
                    TableColumn(projects ? "Project" : "Application", value: \.name) { row in
                        HStack(spacing: 8) {
                            if projects { Image(systemName: "folder").foregroundStyle(.teal).frame(width: 20).accessibilityHidden(true) }
                            else { AppIcon(id: row.id, kind: row.kind) }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    if !projects { KindBadge(kind: row.kind) }
                                }
                                if projects {
                                    let ports = OverviewPresentation.distinctPorts(row.group.processes)
                                    if !ports.isEmpty {
                                        Text(verbatim: localizedFormat(ports.count == 1 ? "Port %@" : "Ports %@", ports.map(String.init).joined(separator: " · ")))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    } else {
                                        Text(row.group.processes.allSatisfy { $0.portAvailability == .available } ? "No open ports" : "Some ports can't be read")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }.width(min: 170, ideal: 260)
                    TableColumn("CPU (% of Mac)", value: \.cpuSort) { row in Text(macShare(row.cpu, cores: cores)).monospacedDigit().help(coresText(row.cpu)) }.width(min: 100, ideal: 110)
                    TableColumn("Memory", value: \.memorySort) { row in
                        Text(bytes(row.memory) + (row.memoryMethod == .rss ? " RSS" : row.memoryMethod == .mixed ? " mixed" : "")).monospacedDigit()
                            .help(localized(row.memoryMethod.rawValue))
                    }.width(min: 90, ideal: 120)
                    TableColumn("Processes", value: \.processCount) { row in
                        Text(verbatim: row.partial ? localizedFormat("%ld, some unread", row.processCount) : String(row.processCount)).monospacedDigit()
                            .help(row.partial ? localized("Some of its processes couldn't be read, so its CPU and memory may be higher.") : "")
                    }.width(min: 80, ideal: 120)
                }.frame(minHeight: 180)
                if let row = rows.first(where: { $0.id == model.selectedGroupID }) {
                    // Its own identity per group, so a question asked for one group never opens over another.
                    GroupInspector(model: model, group: row.group, projects: projects).id(row.group.id).frame(minHeight: 200, maxHeight: .infinity)
                } else {
                    Text("Select a row to see its processes and history.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }.padding(24)
            .onChange(of: model.groupNavigationRevision) { _, _ in search = ""; kindFilter = nil }
    }
}

struct GroupInspector: View {
    @Bindable var model: AppModel
    let group: ResourceGroup
    let projects: Bool
    @State private var aliasText = ""
    @State private var pendingDeletion: PendingHistoryDeletion?
    /// Why its processes are together. Said once when it is the same for all of them.
    private var sharedReason: String? { Set(group.processes.map(\.groupingReason)).count == 1 ? group.processes.first?.groupingReason : nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeading(title: projects ? model.alias(group.id, fallback: group.name) : model.displayName(group.id, fallback: group.name),
                               subtitle: localizedFormat("%@ of Mac (%@) · %@ · %@", macShare(group.cpuPercent, cores: model.snapshot.system.logicalCPUCount), coresText(group.cpuPercent), bytes(group.memoryBytes), localized(group.memoryMethod.rawValue)))
                Spacer()
                Button("View history") { model.historyEntity = (projects ? "project:" : "app:") + group.id; model.destination = .history }
            }
            // Side by side, so the processes keep the pane's whole height.
            HStack(alignment: .top, spacing: 20) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(group.processes.sorted { ($0.cpuPercent ?? -1) > ($1.cpuPercent ?? -1) }) { process in
                            Button { model.selectedProcess = process } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(process.name).font(.callout.weight(.medium))
                                        if sharedReason == nil { Text(process.groupingReason).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                    }
                                    Spacer()
                                    Text("PID \(process.identity.pid)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                    Text(macShare(process.cpuPercent, cores: model.snapshot.system.logicalCPUCount)).font(.caption.monospacedDigit()).frame(width: 70, alignment: .trailing)
                                    Text(bytes(process.memoryBytes)).font(.caption.monospacedDigit()).frame(width: 90, alignment: .trailing)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }.padding(.vertical, 9).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            TextField("Custom name", text: $aliasText).textFieldStyle(.roundedBorder)
                            Button("Save name") { model.setAlias(group.id, value: aliasText) }.disabled(aliasText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        Toggle("Exclude from saved history", isOn: Binding(get: {
                            projects ? model.settings.excludedProjects.contains(group.id) : model.settings.excludedApplications.contains(group.id)
                        }, set: { excluded in Task { pendingDeletion = await model.changeOrAsk(AppModel.exclusion(group.id, projects: projects, excluded: excluded)) } }))
                            .confirmsHistoryDeletion($pendingDeletion, model: model)
                        if let sharedReason { Text(verbatim: sharedReason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        if projects { Text(group.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                        GroupHistorySummary(model: model, entityID: (projects ? "project:" : "app:") + group.id)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(width: 260)
            }
        }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 10))
            .onAppear { aliasText = model.alias(group.id, fallback: group.name) }
    }
}

/// Keeps retained interval measurements beside the current process breakdown.
struct GroupHistorySummary: View {
    @Bindable var model: AppModel
    let entityID: String
    private var points: [HistoryAggregate] {
        model.inspectorHistoryEntity == entityID ? model.inspectorHistoryPoints : []
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.settings.retention == .off ? "Last 15 minutes, not saved" : "History").font(.caption.weight(.semibold))
                if model.settings.retention != .off {
                Picker("History range beside process breakdown", selection: $model.historyHours) {
                    Text("1 hour").tag(1.0); Text("24 hours").tag(24.0)
                    Text("7 days").tag(168.0); Text("30 days").tag(720.0)
                }.labelsHidden().frame(width: 150)
                }
                Spacer()
            }
            if points.isEmpty && model.inspectorHistoryPending { ProgressView("Loading history…").font(.caption) }
            else if let queryError = model.inspectorHistoryError { Text(verbatim: queryError).foregroundStyle(.secondary) }
            else if points.isEmpty {
                Text(model.settings.retention == .off ? "Nothing measured in this time." : "Nothing saved in this time. Quiet background processes are saved together as Other quiet processes.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                let cpu = points.compactMap(\.cpu.maximum).max()
                let memory = points.compactMap(\.memory.maximum).max()
                Text(localizedFormat("Highest CPU: %@ of this Mac (%@). Highest memory: %@.", macShare(cpu, cores: model.snapshot.system.logicalCPUCount), coresText(cpu), bytes(memory.map { UInt64(max(0, $0)) })))
                    .font(.caption.monospacedDigit())
            }
        }
    }
}

/// One listener per process and port. IPv4 and IPv6 sockets on the same port share a row, and each keeps
/// its own family, address and scope (M-06); identity stays the process, never the port number.
struct PortRow: Identifiable {
    let process: ProcessSample
    let port: UInt16
    let endpoints: [Endpoint]
    let projectName: String
    var id: String { process.id + ":" + String(port) }
    var portSort: Int { Int(port) }
    var pidSort: Int32 { process.identity.pid }
    var memorySort: Int64 { process.memoryBytes.map { Int64(clamping: $0) } ?? -1 }
    var listener: String { process.name }
}
struct PortsScreen: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var selected: String?
    @State private var sortOrder = [KeyPathComparator(\PortRow.portSort)]
    private var rows: [PortRow] {
        guard model.fullWindowVisible else { return [] }
        let query = search.trimmingCharacters(in: .whitespaces)
        var result: [PortRow] = []
        for process in model.snapshot.processes where !process.endpoints.isEmpty {
            let projectName = process.projectPath.map { model.alias($0, fallback: URL(fileURLWithPath: $0).lastPathComponent) } ?? localized("No project")
            for (port, endpoints) in Dictionary(grouping: process.endpoints, by: \.port) {
                if !query.isEmpty && !(String(port).contains(query) || process.name.localizedCaseInsensitiveContains(query) || projectName.localizedCaseInsensitiveContains(query)) { continue }
                result.append(PortRow(process: process, port: port, endpoints: endpoints.sorted { $0.family < $1.family }, projectName: projectName))
            }
        }
        result.sort(using: sortOrder)
        // An exact port match always leads, whatever the sort.
        if let exact = UInt16(query) { result.sort { ($0.port == exact ? 0 : 1) < ($1.port == exact ? 0 : 1) } }
        return result
    }
    var body: some View {
        let rows = rows
        let processes = model.fullWindowVisible ? model.snapshot.processes : []
        VStack(alignment: .leading, spacing: 14) {
            SearchField(prompt: localized("Search a port, process or project"), text: $search, request: model.searchRequest)
            Text(verbatim: localizedFormat("Read from macOS for %ld of %ld processes. Amid never connects to a port or looks at traffic.", processes.count { $0.portAvailability == .available }, processes.count))
                .font(.caption).foregroundStyle(.secondary)
            if rows.isEmpty {
                EmptyState(title: search.isEmpty ? localized("No open ports found") : localized("No matches"), detail: localized("Amid can't see ports inside containers, or those of processes macOS keeps private."), symbol: "network.slash")
            } else {
                Table(rows, selection: $selected, sortOrder: $sortOrder) {
                    TableColumn("Port", value: \.portSort) { row in Text(String(row.port)).fontWeight(.semibold).monospacedDigit() }.width(50)
                    TableColumn("Process", value: \.listener) { row in Text(row.process.name).lineLimit(1) }.width(min: 90, ideal: 120)
                    TableColumn("Project", value: \.projectName) { row in Text(row.projectName).lineLimit(1) }.width(min: 80, ideal: 110)
                    TableColumn("Addresses") { row in
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(row.endpoints) { endpoint in
                                Text(verbatim: "\(endpoint.address) · \(endpoint.family) · \(portReach(endpoint.scope))").font(.caption.monospacedDigit()).lineLimit(1).truncationMode(.middle)
                                    .help(Text(verbatim: "\(endpoint.family) \(endpoint.address)"))
                            }
                        }
                    }.width(min: 160, ideal: 185)
                    TableColumn("Memory", value: \.memorySort) { row in Text(bytes(row.process.memoryBytes) + (row.process.memoryMethod == .rss ? " RSS" : "")).monospacedDigit() }.width(min: 70, ideal: 75)
                    TableColumn("PID", value: \.pidSort) { row in Text(String(row.process.identity.pid)).monospacedDigit() }.width(min: 50, ideal: 55)
                }.frame(minHeight: 180, maxHeight: .infinity)
                    // Return and double-click open what the button below opens.
                    .contextMenu(forSelectionType: String.self) { ids in
                        if let row = rows.first(where: { ids.contains($0.id) }) { Button("Show process") { model.selectedProcess = row.process } }
                    } primaryAction: { ids in model.selectedProcess = rows.first { ids.contains($0.id) }?.process }
                if let row = rows.first(where: { $0.id == selected }) {
                    HStack {
                        Text(verbatim: localizedFormat("%@ on port %@, %@", row.process.name, String(row.port), row.projectName)).font(.callout)
                        Spacer()
                        Button("Show process") { model.selectedProcess = row.process }.buttonStyle(.borderedProminent)
                    }
                }
            }
            Text("Amid can stop only development servers it recognizes, and asks you first.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24)
    }
}

struct ProcessDetail: View {
    @Bindable var model: AppModel
    let process: ProcessSample
    @Environment(\.dismiss) private var dismiss
    @State private var stopPreview: StopPreview?
    @State private var showStopConfirmation = false
    @State private var stopResult: StopResult?
    @State private var actionBusy = false
    @State private var developmentConfirmed = false
    private var live: ProcessSample? { model.snapshot.processes.first { $0.identity == process.identity } }
    // A discovery hint only. The controller validates the exact process, path and running code.
    private var canReviewServer: Bool {
        let current = live ?? process
        let path = current.executable
        if URL(fileURLWithPath: path).lastPathComponent == "AmidFixture" || SupportedServerBuilds.canReview(executablePath: path) { return true }
        if case .eligible = DeclaredServerEligibility.evaluate(process: current, snapshot: model.snapshot) { return true }
        return false
    }
    var body: some View {
        let process = live ?? self.process
        let preview = ActionSafety.preview(process: process, snapshot: model.snapshot)
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Image(systemName: "terminal").font(.title).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text(process.name).font(.title2.weight(.semibold))
                    Text(process.runtime ?? "Unrecognized runtime").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    KeyValue(name: localized("Identity"), value: "UID \(process.identity.uid) · PID \(process.identity.pid)")
                    KeyValue(name: localized("Process start"), value: Date(timeIntervalSince1970: Double(process.identity.startSeconds)).formatted())
                    KeyValue(name: localized("Observed since"), value: process.observedSince.formatted())
                    KeyValue(name: localized("CPU, % of Mac"), value: macShare(process.cpuPercent, cores: model.snapshot.system.logicalCPUCount))
                    KeyValue(name: localized("CPU, cores in use"), value: coresText(process.cpuPercent))
                    KeyValue(name: localized(process.memoryMethod.rawValue), value: bytes(process.memoryBytes))
                    KeyValue(name: localized("Executable"), value: process.executable)
                    KeyValue(name: localized("Project"), value: process.projectPath ?? "Unknown / inaccessible")
                    Text("Why it's in this group").font(.headline)
                    Text(process.groupingReason).font(.callout).textSelection(.enabled)
                    Text("Open ports").font(.headline)
                    if process.endpoints.isEmpty { Text("No endpoints observed · \(process.portAvailability.rawValue)").foregroundStyle(.secondary) }
                    ForEach(process.endpoints) { endpoint in
                        Text(verbatim: "\(endpoint.address):\(endpoint.port) · \(endpoint.family) · \(portReach(endpoint.scope))").font(.callout.monospacedDigit()).textSelection(.enabled)
                    }
                    if live == nil {
                        Notice(title: localized("No current observation"), detail: localized("This identity is no longer in the latest accessible sample. It may have exited or become inaccessible. Values above are the last captured reading."), symbol: "clock.badge.questionmark")
                    }
                    if let stopResult {
                        Notice(title: localized("Stop result"), detail: stopResultDetail(stopResult))
                    } else if canReviewServer {
                        Notice(title: localized("Server validation required"), detail: localized("Review checks this exact running build, ownership, project association and endpoints. A familiar executable name alone does not enable Stop."))
                    } else { Notice(title: localized("Read-only process"), detail: preview.disabledReason, symbol: "lock") }
                    if canReviewServer, live != nil {
                        Button(actionBusy ? "Validating…" : "Review graceful stop…") {
                            actionBusy = true
                            developmentConfirmed = false
                            Task {
                                let reviewed = await model.previewStop(process)
                                stopPreview = reviewed; actionBusy = false
                                showStopConfirmation = true
                            }
                        }.disabled(actionBusy)
                    }
                    Text("A signal requires a valid target and your confirmation. Active requests can be interrupted; no force-kill fallback is available.").font(.caption).foregroundStyle(.secondary)
                    Button("Open Activity Monitor") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")) }
                }
            }
        }.padding(26).frame(width: 690, height: 680)
            .sheet(isPresented: $showStopConfirmation) {
                if let stopPreview {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Review this server stop").font(.title2.weight(.semibold))
                        Text("Active requests may be interrupted. Only the exact previewed identity receives one SIGTERM. No retry or force kill.")
                        Text(stopPreview.process.name).font(.headline)
                        Text("UID \(stopPreview.process.identity.uid) · PID \(stopPreview.process.identity.pid) · start \(stopPreview.process.identity.startSeconds).\(stopPreview.process.identity.startMicroseconds)").font(.caption.monospaced()).textSelection(.enabled)
                        Text(stopPreview.process.projectPath ?? "Unknown project").font(.caption.monospaced())
                        ForEach(stopPreview.endpoints) { endpoint in Text("TCP \(endpoint.family) \(endpoint.address):\(endpoint.port)") }
                        if !stopPreview.declaration.isEmpty {
                            if !stopPreview.ancestors.isEmpty {
                                Text("Started by: \((stopPreview.ancestors + [URL(fileURLWithPath: stopPreview.process.executable).lastPathComponent]).joined(separator: " › "))")
                                    .font(.caption.monospaced())
                            }
                            Text("Child processes, which Amid will not signal: \(stopPreview.descendants.count)")
                            ForEach(stopPreview.descendants) { child in
                                let name = model.snapshot.processes.first { $0.identity == child }.map { URL(fileURLWithPath: $0.executable).lastPathComponent } ?? localized("Unavailable")
                                Text("PID \(child.pid) · start \(child.startSeconds).\(child.startMicroseconds) · \(name)").font(.caption.monospaced())
                            }
                            if stopPreview.exposedToNetwork {
                                Notice(title: localized("May be reachable from your network"), detail: localized("This server listens on all interfaces, not only on this Mac."), symbol: "network")
                            }
                            Text("Amid does not read launch arguments. It cannot tell a development server from a model server, notebook or editor service running under the same runtime, so this declaration is yours. A process manager may restart the server.")
                                .font(.callout).foregroundStyle(.secondary)
                            Toggle(stopPreview.declaration, isOn: $developmentConfirmed)
                                .toggleStyle(.checkbox).disabled(actionBusy)
                        } else {
                            Text("Validated children: \(stopPreview.descendants.count)")
                        }
                        if stopPreview.requiresDevelopmentConfirmation && stopPreview.declaration.isEmpty {
                            Text("The project comes from the observed working directory. It does not establish the served directory or whether clients are connected. Active downloads can be interrupted.")
                                .font(.callout).foregroundStyle(.secondary)
                            Text("Supported use: foreground static-file serving, without daemon, chroot, user/group switching, PID-file, syslog or redirect options. Amid does not inspect launch arguments; this declaration is yours.")
                                .font(.caption).foregroundStyle(.secondary)
                            Toggle("This server uses the supported development mode above, and I intend to stop it.", isOn: $developmentConfirmed)
                                .toggleStyle(.checkbox).disabled(actionBusy)
                        }
                        if !stopPreview.canStop { Notice(title: localized("Stop unavailable"), detail: stopPreview.disabledReason) }
                        HStack {
                            // Closed at once: Confirm must not work any more while the cancellation waits its turn.
                            Button("Cancel") { showStopConfirmation = false; Task { _ = await model.confirmStop(stopPreview, confirmed: false) } }.keyboardShortcut(.cancelAction).disabled(actionBusy)
                            Spacer()
                            // Once confirmed it can't be taken back, so nothing here may look as if it could.
                            if actionBusy { ProgressView().controlSize(.small); Text("Stopping…").foregroundStyle(.secondary) }
                            Button("Confirm graceful stop", role: .destructive) {
                                guard showStopConfirmation else { return }
                                actionBusy = true
                                let declaration = developmentConfirmed
                                Task {
                                    stopResult = await model.confirmStop(stopPreview, confirmed: true, developmentConfirmed: declaration)
                                    actionBusy = false; showStopConfirmation = false
                                }
                            }.disabled(!stopPreview.canStop || actionBusy || (stopPreview.requiresDevelopmentConfirmation && !developmentConfirmed))
                        }
                        Text("Preview expires after two minutes; an expired or changed target is refused.").font(.caption).foregroundStyle(.secondary)
                    }.padding(26).frame(width: 630).interactiveDismissDisabled(actionBusy)
                }
            }
    }
}

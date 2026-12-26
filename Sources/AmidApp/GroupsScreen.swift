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

struct ApplicationsScreen: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var kindFilter: GroupKind?
    @State private var sortOrder = [KeyPathComparator(\GroupRow.cpuSort, order: .reverse)]
    private var rows: [GroupRow] {
        // Hidden: no live rows, so the window isn't redrawn and re-sorted every sample. @State survives.
        guard model.fullWindowVisible else { return [] }
        let source = model.applications
        var result: [GroupRow] = []
        result.reserveCapacity(source.count)
        for group in source {
            let kind = group.kind
            if let kindFilter, kind != kindFilter { continue }
            let name = model.displayName(group.id, fallback: group.name)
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
                SearchField(prompt: localized("Search applications or processes"), text: $search, request: model.searchRequest)
                Picker("Kind", selection: $kindFilter) {
                    Text("All").tag(GroupKind?.none)
                    ForEach(GroupKind.allCases) { kind in Text(verbatim: kind.filterTitle).tag(GroupKind?.some(kind)) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityLabel("Kind filter")
                Text(localizedFormat("%ld shown", rows.count)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if rows.isEmpty {
                let filtered = !search.isEmpty || kindFilter != nil
                EmptyState(title: filtered ? localized("No matches") : localized("Nothing to show yet"),
                           detail: localized("Apps appear after the first measurement. Amid can't show processes that macOS keeps private."), symbol: "app.dashed")
            } else {
                Table(rows, selection: $model.selectedGroupID, sortOrder: $sortOrder) {
                    TableColumn("Application", value: \.name) { row in
                        HStack(spacing: 8) {
                            AppIcon(id: row.id, kind: row.kind)
                            Text(verbatim: row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            KindBadge(kind: row.kind)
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
                    GroupInspector(model: model, group: row.group).id(row.group.id).frame(minHeight: 200, maxHeight: .infinity)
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
    @State private var aliasText = ""
    @State private var pendingDeletion: PendingHistoryDeletion?
    /// Why its processes are together. Said once when it is the same for all of them.
    private var sharedReason: String? { Set(group.processes.map(\.groupingReason)).count == 1 ? group.processes.first?.groupingReason : nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeading(title: model.displayName(group.id, fallback: group.name),
                               subtitle: localizedFormat("%@ of Mac (%@) · %@ · %@", macShare(group.cpuPercent, cores: model.snapshot.system.logicalCPUCount), coresText(group.cpuPercent), bytes(group.memoryBytes), localized(group.memoryMethod.rawValue)))
                Spacer()
                Button("View history") { model.historyEntity = "app:" + group.id; model.destination = .history }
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
                            model.settings.excludedApplications.contains(group.id)
                        }, set: { excluded in Task { pendingDeletion = await model.changeOrAsk(AppModel.exclusion(group.id, projects: false, excluded: excluded)) } }))
                            .confirmsHistoryDeletion($pendingDeletion, model: model)
                        if let sharedReason { Text(verbatim: sharedReason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        GroupHistorySummary(model: model, entityID: "app:" + group.id)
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

struct ProcessDetail: View {
    @Bindable var model: AppModel
    let process: ProcessSample
    @Environment(\.dismiss) private var dismiss
    @State private var stopping: ProcessSample?
    private var live: ProcessSample? { model.snapshot.processes.first { $0.identity == process.identity } }
    private var canReviewServer: Bool { model.canReviewStop(live ?? process) }
    var body: some View {
        let process = live ?? self.process
        let preview = ActionSafety.preview(process: process, snapshot: model.snapshot, leftByAgent: model.leftover(holding: process) != nil)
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
                    if canReviewServer, live != nil {
                        Notice(title: localized("Amid can ask it to stop"), detail: localized("It first checks this exact process, its project and its ports, and then asks you."))
                        Button("Stop…") { stopping = process }
                    } else { Notice(title: localized("Read-only process"), detail: preview.disabledReason, symbol: "lock") }
                    Button("Open Activity Monitor") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")) }
                }
            }
        }.padding(26).frame(width: 690, height: 680)
            .sheet(item: $stopping) { StopReviewSheet(model: model, process: $0) }
    }
}

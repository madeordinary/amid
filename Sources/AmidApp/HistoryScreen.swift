import SwiftUI
import Charts
import AmidCore

struct HistoryScreen: View {
    @Bindable var model: AppModel
    @State private var showDetails = false
    private var points: [HistoryAggregate] {
        if model.settings.retention == .off { return model.recentHistoryPoints }
        return model.aggregates
    }
    private var entities: [(String, String)] {
        var values = ["system": "System"]
        if model.settings.retention == .off { values.merge(model.recentHistoryNames) { _, new in new } }
        else { values.merge(model.retainedHistoryNames) { _, new in new } }
        // After a privacy clear, retain the selected tag without retaining its former identifying label.
        if values[model.historyEntity] == nil { values[model.historyEntity] = localized("Selected resource") }
        let named = values.map { ($0.key, model.historyDisplayName(entityID: $0.key, fallback: $0.value)) }
        // System and the folded row first, then names alphabetically.
        func rank(_ id: String) -> Int { id == "system" ? 0 : id == "other" ? 1 : 2 }
        return named.sorted { rank($0.0) == rank($1.0) ? $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending : rank($0.0) < rank($1.0) }
    }
    private var isSystem: Bool { model.historyEntity == "system" }
    // Not model.snapshot: reading it would redraw every chart each sample.
    private var cores: Int { max(1, ProcessInfo.processInfo.processorCount) }
    /// History stores System CPU as a share of the Mac and app CPU as raw % of one core; charts use % of Mac for both.
    private func macPercent(_ value: Double?) -> Double? { value.map { isSystem ? $0 : $0 / Double(cores) } }
    var body: some View {
        let points = points
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("Resource", selection: $model.historyEntity) {
                    ForEach(entities, id: \.0) { item in Text(verbatim: item.1).tag(item.0) }
                }.frame(maxWidth: 320)
                Spacer()
                if model.settings.retention == .off {
                    Text("Last 15 minutes · memory only").font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("Range", selection: $model.historyHours) {
                        Text("1 hour").tag(1.0); Text("24 hours").tag(24.0); Text("7 days").tag(168.0); Text("30 days").tag(720.0)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 330).frame(height: 30)
                }
            }
            if model.settings.retention == .off {
                Notice(title: localized("Saved history is off"), detail: localized("Live samples stay in a bounded 15-minute memory ring and are cleared on lock or quit. Choose retention in Settings to begin saving aggregates."))
            }
            if model.shortenedByCap { Notice(title: localized("Storage cap shortened this history"), detail: localized("Amid enforced its 250 MiB cap after retention and rollups. Older aggregates were removed.")) }
            if model.historyEntity == "other" {
                Notice(title: localized("Other quiet processes"), detail: localized("Background processes that have not used at least 1% of one core or 100 MB recently are saved together as this one row. An app or service is saved on its own once it becomes active, and installed apps and projects are always saved on their own."))
            }
            if points.isEmpty && model.historyQueryPending { ProgressView("Loading history…") }
            else if let queryError = model.historyQueryError { Text(verbatim: queryError).foregroundStyle(.secondary) }
            else if points.isEmpty {
                EmptyState(title: model.settings.retention == .off ? localized("No observations in the memory window") : localized("No saved measurements in this range"), detail: model.settings.retention == .off ? localized("Sleep, lock and missing samples are gaps; no earlier activity is reconstructed.") : localized("History begins after your choice. Sleep, quit and missing samples are gaps; no earlier activity is reconstructed. Quiet background processes are saved within Other quiet processes until they become active."), symbol: "clock.arrow.circlepath")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        summary(points)
                        SectionHeading(title: localized("CPU, % of Mac"), subtitle: model.settings.retention == .off ? localized("Each mark is one observation from the memory window. Missing intervals remain gaps.") : localized("Each mark is a saved bucket: its average, with a line for the recorded range."))
                        Chart(points) { point in
                            if let average = macPercent(point.cpu.average) {
                                RuleMark(x: .value("Time", point.start), yStart: .value("Minimum", macPercent(point.cpu.minimum) ?? average), yEnd: .value("Maximum", macPercent(point.cpu.maximum) ?? average))
                                    .foregroundStyle(.teal.opacity(0.4))
                                PointMark(x: .value("Time", point.start), y: .value("CPU, % of Mac", average)).foregroundStyle(.teal).symbolSize(16)
                                    .accessibilityLabel(point.start.formatted())
                                    .accessibilityValue(localizedFormat("CPU average %@ of Mac; coverage %ld percent", percent(average), Int(point.cpuCoverage * 100)))
                            }
                        }.chartYAxisLabel(localized("% of Mac")).frame(height: 160)
                        SectionHeading(title: isSystem ? localized("Memory, active pages") : localized("Memory"), subtitle: isSystem ? localized("System memory history records macOS active pages, not memory used.") : localized("Physical footprint, or RSS where macOS allows only that (see details)."))
                        Chart(points) { point in
                            if let average = point.memory.average {
                                RuleMark(x: .value("Time", point.start), yStart: .value("Minimum", (point.memory.minimum ?? average) / 1_073_741_824), yEnd: .value("Maximum", (point.memory.maximum ?? average) / 1_073_741_824))
                                    .foregroundStyle(.indigo.opacity(0.35))
                                PointMark(x: .value("Time", point.start), y: .value("GB", average / 1_073_741_824)).foregroundStyle(.indigo).symbolSize(16)
                                    .accessibilityLabel(point.start.formatted())
                                    .accessibilityValue(localizedFormat("Memory average %@", bytes(UInt64(max(0, average)))))
                            }
                        }.chartYAxisLabel(localized("GiB")).frame(height: 140)
                        if isSystem && points.contains(where: { $0.swap.average != nil }) {
                            SectionHeading(title: localized("Swap used"), subtitle: localized("Memory macOS moved to disk, with the pressure levels seen in each bucket."))
                            // Shape and color both encode the worst pressure in the bucket, with a legend.
                            Chart(points) { point in
                                if let average = point.swap.average {
                                    PointMark(x: .value("Time", point.start), y: .value("GB", average / 1_073_741_824))
                                        .foregroundStyle(by: .value("Pressure", worstPressure(point.pressureStates)))
                                        .symbol(by: .value("Pressure", worstPressure(point.pressureStates))).symbolSize(28)
                                        .accessibilityLabel(point.start.formatted())
                                        .accessibilityValue(localizedFormat("Swap %@; pressure %@", bytes(UInt64(max(0, average))), pressureList(point.pressureStates)))
                                }
                            }
                            .chartForegroundStyleScale([localized("Normal"): Color.gray, localized("Warning"): Color.orange, localized("Critical"): Color.red, localized("Not reported"): Color.secondary])
                            .chartYAxisLabel(localized("GiB")).frame(height: 120)
                        }
                        badges(points)
                        DisclosureGroup(localized("Measurement details"), isExpanded: $showDetails) {
                            Table(points.suffix(250).reversed()) {
                                TableColumn("Time") { p in Text(p.start.formatted(date: .abbreviated, time: .shortened)) }.width(min: 120, ideal: 160)
                                TableColumn("CPU avg / max, % of Mac") { p in Text("\(percent(macPercent(p.cpu.average))) / \(percent(macPercent(p.cpu.maximum)))").monospacedDigit() }.width(min: 150, ideal: 170)
                                TableColumn("Memory avg / max") { p in Text("\(bytes(p.memory.average.map { UInt64(max(0,$0)) })) / \(bytes(p.memory.maximum.map { UInt64(max(0,$0)) }))").font(.caption.monospacedDigit()) }
                                TableColumn("CPU / memory coverage") { p in Text("\(Int(p.cpuCoverage * 100))% / \(Int(p.memoryCoverage * 100))%\(p.metricCoverageEstimated ? " est." : "")\(p.partial ? " · partial" : "")").font(.caption) }.width(155)
                                TableColumn("Actual cadence") { p in Text(historyCadence(p.cadences)).monospacedDigit() }.width(110)
                                TableColumn("Recorded gap") { p in
                                    Text(localizedFormat("%@ s", p.gapSeconds.formatted(.number.precision(.fractionLength(1))))).monospacedDigit()
                                        .help("Interrupted time is recorded at the next observation and may span earlier buckets. Empty periods remain gaps.")
                                }.width(110)
                                TableColumn("Memory method") { p in Text(p.entityID == "system" ? "Active pages" : p.memoryMethods.isEmpty ? "Unknown" : p.memoryMethods.map(\.rawValue).sorted().joined(separator: " / ")).font(.caption) }.width(145)
                                // A column block holds at most ten columns; the System-only readings are grouped.
                                Group {
                                    TableColumn("Swap avg / max") { p in Text(swapText(p)).font(.caption.monospacedDigit()) }.width(140)
                                    TableColumn("Pressure") { p in Text(p.entityID == "system" ? pressureList(p.pressureStates) : "—").font(.caption) }.width(110)
                                    TableColumn("Load · 1 / 5 / 15 min") { p in Text(loadText(p)) }.width(150)
                                    TableColumn("Samples") { p in Text(String(p.samples)) }.width(65)
                                }
                            }.frame(minHeight: 220)
                        }
                    }
                }
            }
        }.padding(24)
    }
    private func loadText(_ point: HistoryAggregate) -> String {
        [point.load1.average, point.load5.average, point.load15.average]
            .map { value -> String in value.map { $0.formatted(.number.precision(.fractionLength(2))) } ?? "—" }
            .joined(separator: " / ")
    }
    private func swapText(_ point: HistoryAggregate) -> String {
        guard point.entityID == "system" else { return "—" }
        let average: UInt64? = point.swap.average.map { UInt64(max(0, $0)) }
        let maximum: UInt64? = point.swap.maximum.map { UInt64(max(0, $0)) }
        return bytes(average) + " / " + bytes(maximum)
    }
    private func worstPressure(_ states: Set<Pressure>) -> String {
        states.contains(.critical) ? localized("Critical") : states.contains(.warning) ? localized("Warning") : states.contains(.normal) ? localized("Normal") : localized("Not reported")
    }
    private func pressureList(_ states: Set<Pressure>) -> String {
        let known = [Pressure.normal, .warning, .critical].filter(states.contains)
        return known.isEmpty ? localized("Not reported") : known.map { localized($0.rawValue.capitalized) }.joined(separator: ", ")
    }
    /// Count-weighted averages over saved buckets, peaks from recorded maxima.
    @ViewBuilder
    private func summary(_ points: [HistoryAggregate]) -> some View {
        let cpuCount = points.reduce(0) { $0 + $1.cpu.count }, memoryCount = points.reduce(0) { $0 + $1.memory.count }
        let cpuAverage = cpuCount > 0 ? points.reduce(0.0) { $0 + $1.cpu.sum } / Double(cpuCount) : nil
        let memoryAverage = memoryCount > 0 ? points.reduce(0.0) { $0 + $1.memory.sum } / Double(memoryCount) : nil
        let cpuPeak = points.compactMap(\.cpu.maximum).max(), memoryPeak = points.compactMap(\.memory.maximum).max()
        let swapPeak = points.compactMap(\.swap.maximum).max()
        let pressures = points.reduce(into: Set<Pressure>()) { $0.formUnion($1.pressureStates) }
        VStack(alignment: .leading, spacing: 8) {
            Text("In this range").font(.headline)
            HStack(spacing: 12) {
                MetricCard(title: localized("CPU average"), value: percent(macPercent(cpuAverage)), detail: localizedFormat("peak %@ of Mac", percent(macPercent(cpuPeak))), symbol: "cpu")
                MetricCard(title: isSystem ? localized("Active memory average") : localized("Memory average"), value: bytes(memoryAverage.map { UInt64(max(0, $0)) }), detail: localizedFormat("peak %@", bytes(memoryPeak.map { UInt64(max(0, $0)) })), symbol: "memorychip")
                if isSystem {
                    MetricCard(title: localized("Swap peak"), value: bytes(swapPeak.map { UInt64(max(0, $0)) }), detail: localizedFormat("Pressure seen: %@", pressureList(pressures)), symbol: "externaldrive")
                }
            }
        }
    }
    /// Gaps, cadence changes and RSS fallback stay visible without opening the details table.
    @ViewBuilder
    private func badges(_ points: [HistoryAggregate]) -> some View {
        let gaps = points.filter { $0.gapSeconds > 0 }
        let gapSeconds = gaps.reduce(0.0) { $0 + $1.gapSeconds }
        let cadences = points.reduce(into: Set<Double>()) { $0.formUnion($1.cadences) }
        let rss = points.filter { $0.memoryMethods.contains(.rss) }.count
        let partial = points.filter(\.partial).count
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
            StatusBadge(text: gaps.isEmpty ? localized("No recorded gaps") : localizedFormat("Gaps in %ld buckets · %@", gaps.count, duration(gapSeconds)), symbol: gaps.isEmpty ? "checkmark.circle" : "clock.badge.exclamationmark")
            StatusBadge(text: localizedFormat("Cadence %@", historyCadence(cadences)), symbol: "metronome")
            if rss > 0 { StatusBadge(text: localizedFormat("RSS fallback in %ld buckets", rss), symbol: "exclamationmark.circle") }
            if partial > 0 { StatusBadge(text: localizedFormat("Partial coverage in %ld buckets", partial), symbol: "circle.lefthalf.filled") }
        }
    }
}

struct AlertsScreen: View {
    @Bindable var model: AppModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Notice(title: localized("Evidence, not a diagnosis"), detail: localized("Rules require sustained measurements. Notifications are limited to one per category and entity per hour. Exclude expected build or render workloads in Applications."), symbol: "bell")
                if model.alertEvents.isEmpty {
                    EmptyState(title: localized("No recorded alerts"), detail: localized("Missing or stale measurements do not trigger events. In-app alerts work without notification permission."), symbol: "checkmark.circle")
                }
                ForEach(model.alertEvents) { event in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(model.alertHeadline(event), systemImage: event.recoveredAt == nil ? "exclamationmark.circle" : "checkmark.circle").font(.headline)
                            Spacer()
                            Text(event.observationSuspended ? "Observation interrupted" : event.recoveredAt == nil ? "Active" : "Recovered").font(.caption.weight(.medium))
                        }
                        Text(event.detail).font(.callout).textSelection(.enabled)
                        Text("Observed \(event.startedAt.formatted()) · Updated \(event.updatedAt.formatted())").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            switch event.category {
                            case .appCPU, .appMemoryGrowth:
                                Button("Show application") { model.openGroup(event.entityID, projects: false) }
                                Button("View history") { model.historyEntity = "app:" + event.entityID; model.destination = .history }
                            case .lowActivityServer:
                                Button("Show ports") { model.destination = .ports }
                            case .memoryPressure, .swapGrowth:
                                Button("View system history") { model.historyEntity = "system"; model.destination = .history }
                            case .diskCapacity:
                                EmptyView()
                            }
                            Spacer()
                            Button("Dismiss") { model.dismissAlert(event) }
                        }.buttonStyle(.link)
                    }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 10))
                }
                SectionHeading(title: localized("Published rules"))
                ForEach(AlertCategory.allCases, id: \.rawValue) { category in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(localized(category.title)).font(.callout.weight(.semibold))
                        Text(ruleDescription(category)).font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 6)
                }
            }.padding(24)
        }
    }
}
func ruleDescription(_ category: AlertCategory) -> String {
    switch category {
    case .memoryPressure: localized("Warning or critical pressure for 60 seconds. Recover after five minutes of normal pressure.")
    case .appCPU: localized("An application averages at least 25% of this Mac's total CPU (a quarter of all cores) for five minutes.")
    case .appMemoryGrowth: localized("At least 1 GiB and 25% growth over 30 continuously observed minutes using a consistent memory method. This is not a leak diagnosis.")
    case .swapGrowth: localized("At least 1 GiB swap growth over 15 minutes while pressure is warning or critical. Swap alone does not establish trouble.")
    case .diskCapacity: localized("Startup available capacity below your threshold (10 GiB by default) for five minutes.")
    case .lowActivityServer: localized("A recognized native listener observed continuously for two hours, with average CPU below 1% of one core over the last 30 minutes. In-app only; this does not mean unused or safe to stop.")
    }
}

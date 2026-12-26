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
    /// What the charts span: the whole range that was chosen, even where nothing was measured.
    private var span: ClosedRange<Date> {
        let end = Date(), seconds = model.settings.retention == .off ? 900 : model.historyHours * 3600
        return end.addingTimeInterval(-seconds)...end
    }
    private func chart(_ points: [HistoryAggregate], metric: KeyPath<HistoryAggregate, MetricAggregate>, color: Color, scale: @escaping (Double) -> Double,
                       describe: @escaping (HistoryAggregate, Double) -> String) -> some View {
        Chart(HistoryRun.points(points, metric: metric)) { item in
            let low = scale(item.point[keyPath: metric].minimum ?? item.average), high = scale(item.point[keyPath: metric].maximum ?? item.average)
            if item.alone {
                RuleMark(x: .value("Time", item.point.start), yStart: .value("Minimum", low), yEnd: .value("Maximum", high)).foregroundStyle(color.opacity(0.35)).accessibilityHidden(true)
                PointMark(x: .value("Time", item.point.start), y: .value("Average", scale(item.average))).foregroundStyle(color).symbolSize(16)
                    .accessibilityLabel(item.point.start.formatted()).accessibilityValue(describe(item.point, scale(item.average)))
            } else {
                AreaMark(x: .value("Time", item.point.start), yStart: .value("Minimum", low), yEnd: .value("Maximum", high), series: .value("Range", item.run))
                    .foregroundStyle(color.opacity(0.18)).accessibilityHidden(true)
                LineMark(x: .value("Time", item.point.start), y: .value("Average", scale(item.average)), series: .value("Average", item.run))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.5))
                    .accessibilityLabel(item.point.start.formatted()).accessibilityValue(describe(item.point, scale(item.average)))
            }
        }.chartXScale(domain: span)
    }
    var body: some View {
        let points = points
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("Resource", selection: $model.historyEntity) {
                    ForEach(entities, id: \.0) { item in Text(verbatim: item.1).tag(item.0) }
                }.labelsHidden().frame(maxWidth: 320, alignment: .leading)
                Spacer()
                if model.settings.retention == .off {
                    Text("Last 15 minutes, not saved").font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("Range", selection: $model.historyHours) {
                        Text("1 hour").tag(1.0); Text("24 hours").tag(24.0); Text("7 days").tag(168.0); Text("30 days").tag(720.0)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 330).frame(height: 30)
                }
            }
            if model.settings.retention == .off {
                Notice(title: localized("Saved history is off"), detail: localized("Amid keeps the last 15 minutes in memory only, and forgets them when you lock the screen or quit. Choose how long to keep history in Settings."))
            }
            if model.shortenedByCap { Notice(title: localized("Older history was removed to save space"), detail: localized("Amid never uses more than 250 MB for history, so it removed the oldest measurements.")) }
            if model.historyEntity == "other" {
                Notice(title: localized("Other quiet processes"), detail: localized("Background processes that have not used at least 1% of one core or 100 MB recently are saved together as this one row. An app or service is saved on its own once it becomes active, and installed apps and projects are always saved on their own."))
            }
            if points.isEmpty && model.historyQueryPending { ProgressView("Loading history…") }
            else if let queryError = model.historyQueryError { Text(verbatim: queryError).foregroundStyle(.secondary) }
            else if points.isEmpty {
                EmptyState(title: model.settings.retention == .off ? localized("Nothing measured in the last 15 minutes") : localized("Nothing saved in this range"), detail: model.settings.retention == .off ? localized("Nothing is measured while your Mac sleeps or is locked.") : localized("Nothing is measured while your Mac sleeps or is locked, or while Amid isn't running. Quiet background processes are saved together as Other quiet processes until they become active."), symbol: "clock.arrow.circlepath")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        summary(points)
                        SectionHeading(title: localized("CPU, % of Mac"), subtitle: localized("The line is the average, and the band runs from the lowest to the highest reading. Breaks are times nothing was measured."))
                        chart(points, metric: \.cpu, color: .teal) { macPercent($0) ?? 0 } describe: { point, average in
                            localizedFormat("CPU average %@ of Mac; coverage %ld percent", percent(average), Int(point.cpuCoverage * 100))
                        }.chartYAxisLabel(localized("% of Mac")).frame(height: 170)
                        SectionHeading(title: isSystem ? localized("Active memory") : localized("Memory"), subtitle: isSystem ? localized("Memory in recent use. It is lower than the memory used that Overview shows.") : localized("What each process holds itself, or its resident memory where macOS gives only that."))
                        chart(points, metric: \.memory, color: .indigo) { $0 / 1_073_741_824 } describe: { _, average in
                            localizedFormat("Memory average %@", bytes(UInt64(max(0, average * 1_073_741_824))))
                        }.chartYAxisLabel(localized("GB")).frame(height: 150)
                        if isSystem && points.contains(where: { $0.swap.average != nil }) {
                            SectionHeading(title: localized("Swap used"), subtitle: localized("Memory macOS moved to disk. Color and shape show the highest memory pressure at the time."))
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
                            .chartXScale(domain: span).chartYAxisLabel(localized("GB")).frame(height: 120)
                        }
                        badges(points)
                        DisclosureGroup(localized("Every measurement in this range"), isExpanded: $showDetails) {
                            Table(points.reversed()) {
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
                            }.frame(height: 320)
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
    /// Averages over the measured time, peaks from recorded maxima.
    @ViewBuilder
    private func summary(_ points: [HistoryAggregate]) -> some View {
        let cpuAverage = points.average(\.cpu, over: \.cpuObservedSeconds), memoryAverage = points.average(\.memory, over: \.memoryObservedSeconds)
        let cpuPeak = points.compactMap(\.cpu.maximum).max(), memoryPeak = points.compactMap(\.memory.maximum).max()
        let swapPeak = points.compactMap(\.swap.maximum).max()
        let pressures = points.reduce(into: Set<Pressure>()) { $0.formUnion($1.pressureStates) }
        VStack(alignment: .leading, spacing: 8) {
            Text("In this range").font(.headline)
            HStack(spacing: 12) {
                MetricCard(title: localized("CPU average"), value: cpuAverage == nil ? "—" : percent(macPercent(cpuAverage)), detail: localizedFormat("peak %@ of Mac", percent(macPercent(cpuPeak))), symbol: "cpu")
                MetricCard(title: isSystem ? localized("Active memory average") : localized("Memory average"), value: memoryAverage.map { bytes(UInt64(max(0, $0))) } ?? "—", detail: localizedFormat("peak %@", bytes(memoryPeak.map { UInt64(max(0, $0)) })), symbol: "memorychip")
                if isSystem {
                    MetricCard(title: localized("Swap peak"), value: swapPeak.map { bytes(UInt64(max(0, $0))) } ?? "—", detail: localizedFormat("Pressure seen: %@", pressureList(pressures)), symbol: "externaldrive")
                }
            }
        }
    }
    /// Gaps, cadence changes and RSS fallback stay visible without opening the details table.
    @ViewBuilder
    private func badges(_ points: [HistoryAggregate]) -> some View {
        let gaps = points.gaps(since: span.lowerBound)
        let gapSeconds = gaps.reduce(0, +)
        let cadences = points.reduce(into: Set<Double>()) { $0.formUnion($1.cadences) }
        let rss = points.filter { $0.memoryMethods.contains(.rss) }.count
        let partial = points.filter(\.partial).count
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
            StatusBadge(text: gaps.isEmpty ? localized("Nothing missing between measurements") : localizedFormat("%@ not measured, in %ld places", duration(gapSeconds), gaps.count), symbol: gaps.isEmpty ? "checkmark.circle" : "clock.badge.exclamationmark")
            StatusBadge(text: localizedFormat("Measured every %@", historyCadence(cadences)), symbol: "metronome")
            if rss > 0 { StatusBadge(text: localizedFormat("Resident memory (RSS) in %ld rows", rss), symbol: "exclamationmark.circle") }
            if partial > 0 { StatusBadge(text: localizedFormat("Some readings missing in %ld rows", partial), symbol: "circle.lefthalf.filled") }
        }
    }
}

extension [HistoryAggregate] {
    /// Seconds nobody measured, one value per interruption. A row carries the whole time since the one before it, which may
    /// have begun before the range that is shown. What the row itself measured is not missing.
    func gaps(since: Date) -> [Double] {
        compactMap { row in
            let shown = Swift.min(row.gapSeconds, row.start.addingTimeInterval(row.resolution).timeIntervalSince(since) - row.observedSeconds)
            return shown > 0 ? shown : nil
        }
    }
}

/// Measurements that follow one another. A line joins those of one run only, so none is drawn over time nobody measured.
struct HistoryRun: Identifiable {
    let point: HistoryAggregate
    let average: Double
    let run: Int
    var alone = false
    var id: String { point.id }
    static func points(_ points: [HistoryAggregate], metric: KeyPath<HistoryAggregate, MetricAggregate>) -> [HistoryRun] {
        var result: [HistoryRun] = [], run = 0, missing = false
        for point in points {
            guard let average = point[keyPath: metric].average else { missing = true; continue }
            // An hourly row may be followed by minute rows, and the last 15 minutes by samples further apart.
            if let last = result.last?.point, missing || point.gapSeconds >= point.resolution / 2
                || point.start.timeIntervalSince(last.start) > max(45, last.resolution + min(last.resolution, point.resolution) / 2) { run += 1 }
            missing = false
            result.append(HistoryRun(point: point, average: average, run: run))
        }
        let sizes = Dictionary(result.map { ($0.run, 1) }, uniquingKeysWith: +)
        for i in result.indices { result[i].alone = sizes[result[i].run] == 1 }
        return result
    }
}

struct AlertsScreen: View {
    @Bindable var model: AppModel
    @State private var showRules = false
    /// What is happening now comes first; the newest change leads in both parts.
    private var events: [AlertEvent] { model.alertEvents.filter(isOpen) + model.alertEvents.filter { !isOpen($0) } }
    private func isOpen(_ event: AlertEvent) -> Bool { event.recoveredAt == nil && !event.observationSuspended }
    private func moment(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if model.alertEvents.isEmpty {
                    EmptyState(title: localized("No alerts"), detail: localized("Amid tells you here when something stays high for a while. A short spike is not an alert."), symbol: "checkmark.circle")
                }
                ForEach(events) { event in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(model.alertHeadline(event), systemImage: event.recoveredAt == nil ? "exclamationmark.circle" : "checkmark.circle").font(.headline)
                            Spacer()
                            Text(event.recoveredAt != nil ? "Over" : event.observationSuspended ? "No longer watched" : "Happening now").font(.caption.weight(.medium))
                        }
                        Text(event.detail).font(.callout).textSelection(.enabled)
                        Text(verbatim: localizedFormat("Began %@, last seen %@", moment(event.startedAt), moment(event.updatedAt))).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            switch event.category {
                            case .appCPU, .appMemoryGrowth:
                                Button("Show application") { model.openGroup(event.entityID, projects: false) }
                                Button("View history") { model.openHistory("app:" + event.entityID, since: event.startedAt) }
                            case .lowActivityServer:
                                Button("Show ports") { model.destination = .ports }
                            case .memoryPressure, .swapGrowth:
                                Button("View system history") { model.openHistory("system", since: event.startedAt) }
                            case .diskCapacity:
                                EmptyView()
                            }
                            Spacer()
                            Button("Dismiss") { model.dismissAlert(event) }
                        }.buttonStyle(.link)
                    }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 10))
                }
                DisclosureGroup(localized("When Amid alerts you"), isExpanded: $showRules) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("An alert reports what was measured. It doesn't tell you what is wrong. You get at most one notification an hour for the same thing. If heavy work is normal for an app, exclude it in Applications.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        ForEach(AlertCategory.allCases, id: \.rawValue) { category in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(localized(category.title)).font(.callout.weight(.semibold))
                                Text(ruleDescription(category)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }.accessibilityElement(children: .combine)
                        }
                    }.padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(24)
        }
    }
}
func ruleDescription(_ category: AlertCategory) -> String {
    switch category {
    case .memoryPressure: localized("Memory pressure is at warning or critical for a minute. It ends after five normal minutes.")
    case .appCPU: localized("An app averages at least a quarter of this Mac's total CPU for five minutes.")
    case .appMemoryGrowth: localized("An app grows by at least 1 GB and a quarter of its size in 30 minutes. That alone doesn't mean it leaks.")
    case .swapGrowth: localized("Swap grows by at least 1 GB in 15 minutes while memory pressure is at warning or critical.")
    case .diskCapacity: localized("Free space on the startup disk stays under your limit for five minutes. The limit is 10 GB unless you change it in Settings.")
    case .lowActivityServer: localized("A development server has been open for two hours and used almost no CPU in the last 30 minutes. It may still be in use, so Amid only lists it here and sends no notification.")
    }
}

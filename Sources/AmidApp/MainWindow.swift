import SwiftUI
import AmidCore

struct MainWindow: View {
    @Bindable var model: AppModel
    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "circle.hexagongrid.fill").font(.system(size: 26)).foregroundStyle(.teal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Amid").font(.title2.weight(.semibold))
                        Text("BY MADE ORDINARY").font(.system(size: 8, weight: .medium, design: .rounded)).tracking(1.4).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 20).padding(.vertical, 24)
                List(Destination.allCases, selection: $model.destination) { item in
                    Label(item.title, systemImage: item.symbol).tag(item).padding(.vertical, 5)
                }.listStyle(.sidebar)
                // Live status reads per-sample state and ticks every five seconds; hidden windows skip both.
                VStack(alignment: .leading, spacing: 7) {
                    if model.fullWindowVisible {
                        TimelineView(.periodic(from: .now, by: 5)) { _ in
                            Label(model.statusTitle, systemImage: model.paused ? "pause.circle" : "circle.dotted")
                                .font(.caption.weight(.medium))
                        }
                    }
                    Text("Local. Private. On your Mac.").font(.caption2).foregroundStyle(.secondary)
                }.padding(20)
            }.navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 250)
        } detail: {
            VStack(spacing: 0) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.destination.title).font(.system(size: 29, weight: .semibold, design: .rounded))
                        Text(model.destination.subtitle).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.isVerification { Text("VERIFICATION").font(.caption2.weight(.semibold)).padding(7).background(.quaternary, in: Capsule()) }
                    Button { model.togglePause() } label: { Image(systemName: model.paused ? "play" : "pause") }
                        .disabled(model.settingsLoading)
                        .help(model.paused ? "Resume monitoring" : "Pause monitoring")
                        .accessibilityLabel(model.paused ? "Resume monitoring" : "Pause monitoring")
                    Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh now").accessibilityLabel("Refresh now")
                }.padding(26)
                Divider()
                if let storeError = model.storeError {
                    HStack {
                        Notice(title: localized("Saved history is unavailable"), detail: storeError, symbol: "exclamationmark.triangle")
                        if model.storeErrorRecoverable { Button("Retry history access") { Task { await model.retryStore() } } }
                    }.padding([.horizontal, .top], 20)
                }
                if let error = model.error {
                    HStack {
                        Notice(title: localized("Something needs attention"), detail: error, symbol: "exclamationmark.circle")
                        Button("Dismiss") { model.dismissError() }
                    }.padding([.horizontal, .top], 20)
                }
                GeometryReader { geometry in
                  Group {
                    switch model.destination {
                    case .overview:
                        if model.shouldSuppressHiddenOverview { Color.clear }
                        else { OverviewScreen(model: model) }
                    // A hidden window doesn't rebuild and sort live tables every sample; selection lives in the model.
                    case .applications: if model.fullWindowVisible { GroupsScreen(model: model, projects: false) } else { Color.clear }
                    case .projects: if model.fullWindowVisible { GroupsScreen(model: model, projects: true) } else { Color.clear }
                    case .ports: if model.fullWindowVisible { PortsScreen(model: model) } else { Color.clear }
                    case .history: HistoryScreen(model: model)
                    case .alerts: AlertsScreen(model: model)
                    case .settings: SettingsScreen(model: model)
                    }
                  }.frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                }.clipped()
                Divider()
                if model.fullWindowVisible {
                    HStack {
                        Text(model.coverageDescription)
                        Spacer()
                        Text(model.cadenceDescription)
                    }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 22).padding(.vertical, 11)
                }
            }.background(Color(nsColor: .windowBackgroundColor))
        }
        .sheet(isPresented: $model.showOnboarding) { OnboardingScreen(model: model).interactiveDismissDisabled() }
        .sheet(item: $model.selectedProcess) { ProcessDetail(model: model, process: $0) }
        .background(WindowVisibilityReader { model.fullWindowVisible = $0 }.frame(width: 0, height: 0))
        .task(id: model.destination) { await model.refreshHistoryPresentation() }
        .task(id: model.selectedGroupID) { await model.refreshHistoryPresentation() }
        .task(id: model.fullWindowVisible) { await model.refreshHistoryPresentation() }
    }
}

struct OverviewScreen: View {
    @Bindable var model: AppModel
    @State private var showSystemDetails = false
    @State private var showGlossary = false
    var body: some View {
        let presentation = model.overviewPresentation
        let system = presentation.system
        let cores = system.logicalCPUCount
        let startup = system.volumes.first(where: \.isStartup)
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12, alignment: .top)], spacing: 12) {
                    MetricCard(title: localized("CPU"), value: percent(system.cpuPercent),
                               detail: localizedFormat("of all %ld cores · load %@", cores, system.loadAverage.first.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "—"),
                               symbol: "cpu",
                               footnote: presentation.unattributedCPU.map { localizedFormat("About %@ not attributed", percent($0)) })
                    MetricCard(title: localized("Memory used"), value: bytes(system.memory.used),
                               detail: localizedFormat("of %@ · swap %@", bytes(system.memory.physical), bytes(system.memory.swapUsed)),
                               symbol: "memorychip",
                               badge: .pressure(system.memory.pressure, availability: presentation.availability))
                    MetricCard(title: localized("Startup disk"), value: localizedFormat("%@ free", bytes(startup?.available)),
                               detail: localizedFormat("of %@", bytes(startup?.capacity)), symbol: "internaldrive")
                    MetricCard(title: localized("Power & heat"), value: system.battery.map { percent($0.percent) } ?? localized("Power adapter"),
                               detail: localizedFormat("Thermal state: %@", localized(system.thermalState)),
                               symbol: system.battery == nil ? "powerplug" : "battery.75percent",
                               footnote: system.battery.map(batteryPowerDescription))
                }
                if presentation.availability != .available {
                    Notice(title: model.overviewStatusTitle, detail: localized("Measurements resume when monitoring is available. Missing readings are never shown as zero."))
                }
                if let gap = presentation.unattributedCPU {
                    Label {
                        Text(verbatim: localizedFormat("About %@ of CPU isn't attributed to a process Amid can read: the kernel, %ld processes macOS keeps private, and processes that started and ended between samples (such as build steps).", percent(gap), presentation.inaccessibleCount))
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: "eye.slash").foregroundStyle(.secondary) }
                }
                HStack(alignment: .top, spacing: 24) {
                    rankedList(title: localized("Busiest now"), subtitle: localized("By CPU, as a share of this Mac"), rows: presentation.busiest, cpuFirst: true, cores: cores)
                    rankedList(title: localized("Largest now"), subtitle: localized("By memory"), rows: presentation.applications, cpuFirst: false, cores: cores)
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        SectionHeading(title: localized("Projects & ports"), subtitle: localized("Development work, found from the folder each process runs in."))
                        Spacer()
                        Button(localizedFormat("All %ld projects", presentation.projectCount)) { model.destination = .projects }.buttonStyle(.link)
                        Button(localizedFormat("%ld listeners", presentation.listenerCount)) { model.destination = .ports }.buttonStyle(.link)
                    }
                    if presentation.projects.isEmpty {
                        Text("No project folders observed. Processes in hidden or protected folders stay unattributed.").foregroundStyle(.secondary).font(.callout)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], spacing: 12) {
                            ForEach(presentation.projects) { project in
                                Button { model.openGroup(project.id, projects: true) } label: {
                                    HStack(alignment: .top) {
                                        Image(systemName: "folder").foregroundStyle(.teal).accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(verbatim: model.alias(project.id, fallback: project.name)).font(.callout.weight(.medium)).lineLimit(1)
                                            Text(verbatim: project.portNumbers.isEmpty ? localized("No listening ports observed") : "TCP " + project.ports)
                                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        VStack(alignment: .trailing, spacing: 4) {
                                            Text(verbatim: bytes(project.memoryBytes)).font(.caption.monospacedDigit())
                                            Text(verbatim: macShare(project.cpuPercent, cores: cores)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                    }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityHint(localized("Open project details"))
                            }
                        }
                    }
                }
                DisclosureGroup(localized("System details"), isExpanded: $showSystemDetails) {
                    VStack(alignment: .leading, spacing: 18) {
                        SectionHeading(title: localized("Memory"), subtitle: localized("macOS page categories. App totals use different accounting and need not add up to these."))
                        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 10) {
                            GridRow {
                                KeyValue(name: localized("App memory"), value: bytes(system.memory.appMemory))
                                KeyValue(name: localized("Wired"), value: bytes(system.memory.wired))
                            }
                            GridRow {
                                KeyValue(name: localized("Compressed"), value: bytes(system.memory.compressed))
                                KeyValue(name: localized("Cached files"), value: bytes(system.memory.cachedFiles))
                            }
                            GridRow {
                                KeyValue(name: localized("Swap used"), value: bytes(system.memory.swapUsed))
                                KeyValue(name: localized("Free"), value: bytes(system.memory.free))
                            }
                            GridRow {
                                KeyValue(name: localized("Physical memory"), value: bytes(system.memory.physical))
                                KeyValue(name: localized("Memory pressure"), value: memoryPressureLabel(system.memory.pressure, availability: presentation.availability))
                            }
                        }
                        KeyValue(name: localized("Load · 1 / 5 / 15 min"), value: system.loadAverage.map { $0.formatted(.number.precision(.fractionLength(2))) }.joined(separator: " / "))
                        if let battery = system.battery {
                            KeyValue(name: localized("Battery"), value: "\(percent(battery.percent)) · \(batteryPowerDescription(battery))")
                            KeyValue(name: localized("Battery health"), value: battery.condition)
                        }
                        SectionHeading(title: localized("Local volumes"), subtitle: localized("APFS volumes may share container capacity. These capacities are never summed."))
                        if let message = collectionStatusMessage(system.volumeCollectionStatus, empty: system.volumes.isEmpty, volumes: true) { Text(message).foregroundStyle(.secondary) }
                        ForEach(system.volumes) { volume in
                            HStack {
                                Label(volume.name, systemImage: "internaldrive")
                                Spacer()
                                Text("\(bytes(volume.available)) available of \(bytes(volume.capacity))").monospacedDigit()
                            }.font(.callout).accessibilityElement(children: .combine)
                        }
                        SectionHeading(title: localized("Network interfaces"), subtitle: localized("Interface byte deltas only. Virtual interfaces may overlap; these rates are not added together."))
                        if let message = collectionStatusMessage(system.interfaceCollectionStatus, empty: system.interfaces.isEmpty, volumes: false) { Text(message).foregroundStyle(.secondary) }
                        ForEach(system.interfaces, id: \.id) { interface in
                            HStack {
                                Text(interface.id).font(.callout.monospaced())
                                if interface.isVirtual { Text("Virtual / may overlap").font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                Text("↓ \(throughput(interface.receivedBytesPerSecond))    ↑ \(throughput(interface.sentBytesPerSecond))").font(.callout.monospacedDigit())
                            }.accessibilityElement(children: .combine)
                        }
                    }.padding(.top, 12)
                }.font(.callout)
                HStack {
                    Button { showGlossary = true } label: { Label(localized("About these numbers"), systemImage: "info.circle") }.buttonStyle(.link)
                    Spacer()
                    Text(localizedFormat("%ld groups observed", presentation.groupCount)).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(26)
        }
        .sheet(isPresented: $showGlossary) { GlossarySheet(cores: cores) }
    }
    @ViewBuilder
    private func rankedList(title: String, subtitle: String, rows: [OverviewPresentation.ApplicationRow], cpuFirst: Bool, cores: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeading(title: title, subtitle: subtitle)
                Spacer()
                Button(localized("All applications")) { model.destination = .applications }.buttonStyle(.link)
            }
            ForEach(rows) { group in
                Button { model.openGroup(group.id, projects: false) } label: {
                    RankedRow(name: model.displayName(group.id, fallback: group.name), kind: group.kind,
                              caption: localizedFormat("%ld processes", group.processCount) + (group.memoryMethod == .rss || group.memoryMethod == .mixed ? " · " + localized(group.memoryMethod.rawValue) : ""),
                              primary: cpuFirst ? macShare(group.cpuPercent, cores: cores) : bytes(group.memoryBytes),
                              secondary: cpuFirst ? coresText(group.cpuPercent) : localizedFormat("%@ CPU", macShare(group.cpuPercent, cores: cores)))
                }.buttonStyle(.plain).accessibilityHint(localized("Open application details"))
                Divider()
            }
            if rows.isEmpty { EmptyState(title: localized("Waiting for the first sample"), detail: localized("Accessible processes appear after sampling."), symbol: "app.dashed") }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

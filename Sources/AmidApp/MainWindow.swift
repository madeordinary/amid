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
                        HeaderSubtitle(model: model)
                    }
                    Spacer()
                    if [.overview, .agents].contains(model.destination) || model.keepAwake.session != nil { KeepAwakeMenu(model: model) }
                    if model.isVerification { Text("VERIFICATION").font(.caption2.weight(.semibold)).padding(7).background(.quaternary, in: Capsule()) }
                    Button { model.togglePause() } label: { Image(systemName: model.paused ? "play" : "pause") }
                        .disabled(model.settingsLocked)
                        .help(model.paused ? "Resume monitoring" : "Pause monitoring")
                        .accessibilityLabel(model.paused ? "Resume monitoring" : "Pause monitoring")
                    Button { Task { await model.refreshNow() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh now").accessibilityLabel("Refresh now")
                }.padding(26)
                Divider()
                if model.storeError != nil { StoreErrorNotice(model: model).padding([.horizontal, .top], 20) }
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
                    // These stay mounted so search, sort and selection survive hiding; they skip row work while hidden.
                    case .agents: AgentsScreen(model: model)
                    case .applications: ApplicationsScreen(model: model)
                    case .projects: ProjectsScreen(model: model)
                    case .ports: PortsScreen(model: model)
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
        .sheet(item: $model.stopTarget) { StopReviewSheet(model: model, process: $0) }
        .background(WindowVisibilityReader { model.fullWindowVisible = $0 }.frame(width: 0, height: 0))
        .task(id: model.destination) { await model.refreshHistoryPresentation() }
        .task(id: model.selectedGroupID) { await model.refreshHistoryPresentation() }
        .task(id: model.fullWindowVisible) { await model.refreshHistoryPresentation() }
    }
}

/// What the running agents use together, on their own screen; what the screen is for on the others.
private struct HeaderSubtitle: View {
    let model: AppModel
    var body: some View {
        Text(verbatim: (model.fullWindowVisible ? now : nil) ?? model.destination.subtitle).font(.callout).foregroundStyle(.secondary)
    }
    /// What the screen in front adds up to, once there is something to count.
    private var now: String? {
        switch model.destination {
        case .agents:
            let rows = model.agentRows
            guard !rows.isEmpty, let usage = agentsUsage(rows, cores: model.snapshot.system.logicalCPUCount) else { return nil }
            return localizedFormat("%@, using %@", agentsCount(rows.count, live: model.readingsAreLive), usage)
        case .projects: return model.projects.isEmpty ? nil : model.projectsSummary
        case .ports: return model.snapshot.processes.allSatisfy(\.endpoints.isEmpty) ? nil : model.portsSummary
        default: return nil
        }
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
                if presentation.availability != .available {
                    Notice(title: model.overviewStatusTitle, detail: localized("Measurements resume when monitoring is available. Missing readings are never shown as zero."))
                } else if !presentation.live {
                    Notice(title: model.overviewStatusTitle, detail: localized("These are the last readings, not what is happening now."))
                }
                KeepAwakeNote(keepAwake: model.keepAwake)
                if presentation.availability == .available { agents(presentation) }
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeading(title: localized("This Mac"))
                    HStack(alignment: .top, spacing: 12) {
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
                                   detail: heatText(system.thermalState),
                                   symbol: system.battery == nil ? "powerplug" : "battery.75percent",
                                   footnote: system.battery.map(batteryPowerDescription))
                    }.fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 28) { memory(presentation).frame(minWidth: 330); busiest(presentation, cores: cores).frame(minWidth: 280) }
                    VStack(alignment: .leading, spacing: 24) { memory(presentation); busiest(presentation, cores: cores) }
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        SectionHeading(title: localized("Projects and ports"))
                        Spacer()
                        Button(localizedFormat("All %ld projects", presentation.projectCount)) { model.destination = .projects }.buttonStyle(.link)
                        Button(localizedFormat("All %ld ports", presentation.listenerCount)) { model.destination = .ports }.buttonStyle(.link)
                    }
                    if presentation.projects.isEmpty {
                        Text("No projects yet").foregroundStyle(.secondary).font(.callout)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], spacing: 12) {
                            ForEach(presentation.projects) { project in
                                Button { model.openGroup(project.id, projects: true) } label: {
                                    HStack(alignment: .top) {
                                        Image(systemName: "folder").foregroundStyle(.teal).accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(verbatim: model.alias(project.id, fallback: project.name)).font(.callout.weight(.medium)).lineLimit(1)
                                            Text(verbatim: project.portNumbers.isEmpty ? localized(project.portsRead ? "No open ports" : "Some ports can't be read") : localizedFormat(project.portNumbers.count == 1 ? "Port %@" : "Ports %@", project.ports))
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
                        if let gap = presentation.unattributedCPU {
                            Label {
                                Text(verbatim: localizedFormat("About %@ of CPU isn't attributed to a process Amid can read: the kernel, %ld processes macOS keeps private, and processes that started and ended between samples (such as build steps).", percent(gap), presentation.inaccessibleCount))
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            } icon: { Image(systemName: "eye.slash").foregroundStyle(.secondary) }
                        }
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
    // MARK: Agents
    @ViewBuilder
    private func agents(_ presentation: OverviewPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeading(title: agentsCount(presentation.agentCount, live: presentation.live), subtitle: presentation.agentUsage)
                Spacer()
                Button(presentation.agentCount > presentation.agents.count ? localizedFormat("All %ld agents", presentation.agentCount) : localized("All agents")) { model.destination = .agents }.buttonStyle(.link)
            }
            if !presentation.agents.isEmpty {
                VStack(spacing: 0) {
                    AgentColumns(name: { Text("Agent") }, running: Text("Running"), quiet: nil, cpu: Text("CPU"), memory: Text("Memory"), ports: Text("Ports it opened"))
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.vertical, 7).accessibilityHidden(true)
                    ForEach(presentation.agents) { agent in
                        Divider()
                        Button { model.openAgent(agent.id) } label: { line(agent) }.buttonStyle(.plain)
                            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: agent.name + ", " + agent.place))
                            .accessibilityValue(Text(verbatim: spoken(agent))).accessibilityAddTraits(.isButton).accessibilityHint(localized("Open agent details"))
                    }
                }.background(.background, in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
            }
            if let text = presentation.leftRunning {
                Button { model.openAgent(presentation.leftRunningID) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "hourglass").foregroundStyle(.orange).accessibilityHidden(true)
                        Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                    }.font(.callout).padding(12).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            }
        }
    }
    private func line(_ agent: OverviewPresentation.AgentLine) -> some View {
        AgentColumns(name: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: agent.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Text(verbatim: agent.place).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }, running: Text(verbatim: agent.running), quiet: agent.quiet.map { Text(verbatim: localizedFormat("quiet %@", $0)) }, cpu: Text(verbatim: agent.cpu),
           memory: Text(verbatim: agent.memory), ports: Text(verbatim: agent.ports ?? "—"))
            .font(.callout).padding(.vertical, 8).contentShape(Rectangle())
    }
    private func spoken(_ agent: OverviewPresentation.AgentLine) -> String {
        [localizedFormat("Running for %@", agent.running), agent.quiet.map { localizedFormat("quiet %@", $0) }, localizedFormat("CPU %@ of Mac", agent.spokenCPU),
         localizedFormat("Memory %@", agent.memory), agent.ports.map { localizedFormat("Ports %@", $0) } ?? localized(agent.portsRead ? "No ports opened" : "Some ports can't be read")].compactMap { $0 }.joined(separator: ", ")
    }

    // MARK: Memory and CPU
    private func memory(_ presentation: OverviewPresentation) -> some View {
        let physical = presentation.system.memory.physical ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: localized("What's using memory"), subtitle: localized("Each process is counted once"))
            ForEach(presentation.holders) { holder in
                Button { if let id = holder.applicationID { model.openGroup(id, projects: false) } else { model.openAgent(nil) } } label: {
                    HStack(spacing: 10) {
                        icon(holder)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: model.holderName(holder)).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            if holder.isShared { Text("Not tied to one agent").font(.caption).foregroundStyle(.secondary) }
                            else if case .agents = holder.kind { Text("And everything they started").font(.caption).foregroundStyle(.secondary) }
                        }.frame(width: 158, alignment: .leading)
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.quaternary)
                                if physical > 0 { Capsule().fill(tint(holder)).frame(width: max(4, geometry.size.width * min(1, Double(holder.memoryBytes) / Double(physical)))) }
                            }
                        }.frame(height: 8).accessibilityHidden(true)
                        Text(verbatim: bytes(holder.memoryBytes)).font(.callout.monospacedDigit()).frame(width: 66, alignment: .trailing)
                    }.frame(minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            }
            if presentation.holders.isEmpty { Text("Waiting for the first sample").font(.callout).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }
    @ViewBuilder
    private func icon(_ holder: MemoryHolder) -> some View {
        switch holder.kind {
        case .agents: Image(systemName: Destination.agents.symbol).foregroundStyle(.teal).frame(width: 20).accessibilityHidden(true)
        case .virtualMachine: Image(systemName: "shippingbox").foregroundStyle(.secondary).frame(width: 20).accessibilityHidden(true)
        case .application(let id): AppIcon(id: id, kind: GroupKind.of(applicationID: id, runtime: nil))
        }
    }
    private func tint(_ holder: MemoryHolder) -> Color {
        if case .agents = holder.kind { return .teal }
        return holder.isShared ? .orange : .secondary
    }
    private func busiest(_ presentation: OverviewPresentation, cores: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeading(title: localized("Busiest apps"), subtitle: presentation.agentCount == 0 ? localized("By share of this Mac's CPU") : localized("By share of this Mac's CPU, without your agents"))
                Spacer()
                Button(localized("All applications")) { model.destination = .applications }.buttonStyle(.link)
            }
            ForEach(presentation.busiest) { group in
                Button { model.openGroup(group.id, projects: false) } label: {
                    HStack(spacing: 10) {
                        AppIcon(id: group.id, kind: group.kind)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: model.displayName(group.id, fallback: group.name)).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: localizedFormat("%ld processes", group.processCount)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(verbatim: macShare(group.cpuPercent, cores: cores)).font(.callout.monospacedDigit())
                    }.frame(minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint(localized("Open application details"))
            }
            if presentation.busiest.isEmpty { Text("Waiting for the first sample").font(.callout).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// One set of column widths for the header and every row.
private struct AgentColumns<Name: View>: View {
    @ViewBuilder let name: () -> Name
    let running: Text, quiet: Text?, cpu: Text, memory: Text, ports: Text
    var body: some View {
        HStack(spacing: 12) {
            name().frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) { running; if let quiet { quiet.font(.caption).foregroundStyle(.secondary) } }.lineLimit(1).minimumScaleFactor(0.8).frame(width: 172, alignment: .leading)
            cpu.monospacedDigit().frame(width: 52, alignment: .trailing)
            memory.monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(width: 72, alignment: .trailing)
            ports.monospacedDigit().lineLimit(1).truncationMode(.tail).frame(width: 104, alignment: .leading)
        }.padding(.horizontal, 14)
    }
}

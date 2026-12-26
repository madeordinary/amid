import SwiftUI
import AmidCore

struct OnboardingScreen: View {
    @Bindable var model: AppModel
    @State private var retention: HistoryRetention = .week
    @State private var updateChecks = false
    @State private var launchAtLogin = false
    @State private var notifications = false
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 16) {
                Image(systemName: "circle.hexagongrid.fill").font(.system(size: 48)).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 5) {
                    Text("A little clarity for your Mac.").font(.system(size: 28, weight: .semibold, design: .rounded))
                    Text("Welcome to Amid by Made Ordinary.").foregroundStyle(.secondary)
                }
            }
            Text("Amid connects observed processes to applications, accessible projects and listening ports. It works offline, without an account.").font(.body)
            Notice(title: localized("Metadata, with a clear boundary"), detail: localized("Amid reads process identity, executable paths, resource counters, accessible working directories and project-marker existence. It never reads arguments, environment variables, source contents, prompts, credentials or network payloads."), symbol: "hand.raised")
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose your local history").font(.headline)
                Picker("History duration", selection: $retention) {
                    ForEach(HistoryRetention.allCases, id: \.rawValue) { option in Text(option == .week ? "7 days · recommended" : option.title).tag(option) }
                }.pickerStyle(.segmented).labelsHidden().frame(height: 30)
                Text(retention == .off ? "Off keeps a 15-minute memory ring only, cleared on lock or quit. Your preferences and aliases are encrypted locally." : "Only compact aggregates are retained, encrypted with a per-install Keychain key. Change retention or clear history at any time.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Launch at login", isOn: $launchAtLogin)
                Toggle("Deliver macOS notifications", isOn: $notifications)
                if model.updatesSupported {
                    Toggle("Check for updates weekly", isOn: $updateChecks)
                    Text(UpdateDisclosure.check).font(.callout).foregroundStyle(.secondary)
                }
                Text(model.updatesSupported ? "All of these start off. You can change them in Settings." : "Both start off. You can change them in Settings. This build makes no update requests.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text("Nothing is sampled before you continue.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Start observing") { Task { await model.acceptHistory(retention, updateChecks: updateChecks, launchAtLogin: launchAtLogin, notifications: notifications) } }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(32).frame(width: 680).fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsScreen: View {
    @Bindable var model: AppModel
    @State private var clearConfirm = false
    @State private var showDiagnostics = false
    @State private var boundary = ""
    @State private var pendingDeletion: PendingHistoryDeletion?
    private func ask(_ change: @escaping (inout HistorySettings) -> Void) { Task { pendingDeletion = await model.changeOrAsk(change) } }
    private func save() { Task { await model.saveSettings() } }
    var body: some View {
        Form {
            if model.storeError != nil { StoreErrorNotice(model: model) }
            Section("History & privacy") {
                Picker("Retain aggregate history", selection: Binding(get: { model.settings.retention ?? .week }, set: { choice in ask { $0.retention = choice } })) {
                    ForEach(HistoryRetention.allCases, id: \.rawValue) { option in Text(localized(option.title)).tag(option) }
                }.disabled(model.settingsLocked)
                KeyValue(name: localized("Encrypted storage"), value: bytes(UInt64(model.storageBytes)))
                Toggle("Pause monitoring", isOn: Binding(get: { model.paused }, set: { _ in model.togglePause() })).disabled(model.settingsLocked)
                HStack {
                    Button("Clear History…", role: .destructive) { clearConfirm = true }
                    Button("Preview diagnostics…") { showDiagnostics = true }
                }
                Text("Clear removes app-managed measurements, alerts, action records and caches. It preserves preferences and aliases. Exported files, backups and OS crash dumps remain outside this deletion.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Appearance & startup") {
                Picker("Menu bar metric", selection: $model.settings.numericMenuMetric) {
                    Text("Icon only").tag("none"); Text("CPU").tag("cpu"); Text("Memory used").tag("memory"); Text("CPU and memory used").tag("both")
                }.onChange(of: model.settings.numericMenuMetric) { _, _ in save() }
                Toggle("Launch at login", isOn: Binding(get: { model.settings.launchAtLogin }, set: { enabled in Task { await model.launchAtLogin(enabled) } }))
                Toggle("Deliver macOS notifications", isOn: Binding(get: { model.settings.notificationsEnabled }, set: { enabled in Task { await model.notifications(enabled) } }))
                Text("In-app alerts work without notification permission. Denying permission does not disable monitoring.").font(.caption).foregroundStyle(.secondary)
                if model.updatesSupported {
                    Toggle("Check for updates weekly", isOn: Binding(get: { model.settings.updateChecks }, set: { model.settings.updateChecks = $0; save() }))
                        .disabled(model.settingsLoading)
                    HStack {
                        Text(UpdateDisclosure.status(model.updateStatus)).foregroundStyle(.secondary)
                        Spacer()
                        if model.updateOffer != nil { Button("Install Update…") { model.installUpdate() } }
                        Button("Check Now") { model.checkForUpdates() }.disabled(model.updateStatus == .checking)
                    }
                    Text(UpdateDisclosure.check + " " + UpdateDisclosure.install).font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Update checks", value: localized("Not available in this build"))
                    Text("This build makes no update requests.").font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(model.settingsLocked)
            Section("Keep awake") {
                if model.keepAwake.hasBattery {
                    Picker("Stop at battery level", selection: Binding(get: { model.settings.keepAwakeBatteryFloor }, set: { model.setKeepAwakeBatteryFloor($0) })) {
                        ForEach(Array(stride(from: KeepAwakePolicy.batteryFloors.lowerBound, through: KeepAwakePolicy.batteryFloors.upperBound, by: 10)), id: \.self) { floor in
                            Text(verbatim: (Double(floor) / 100).formatted(.percent.precision(.fractionLength(0)))).tag(floor)
                        }
                    }
                }
                Text("Start it from the menu bar panel or the Agents screen. It always has an end time, and ends when you quit Amid.").font(.callout).foregroundStyle(.secondary)
                Text(verbatim: keepAwakeLimits(hasBattery: model.keepAwake.hasBattery, floor: model.settings.keepAwakeBatteryFloor)).font(.caption).foregroundStyle(.secondary)
            }.disabled(model.settingsLocked)
            Section("Alert rules") {
                ForEach(AlertCategory.allCases, id: \.rawValue) { category in
                    Toggle(localized(category.title), isOn: Binding(get: { model.settings.alertEnabledRules.contains(category.rawValue) }, set: { enabled in
                        if enabled { model.settings.alertEnabledRules.append(category.rawValue) }
                        else { model.settings.alertEnabledRules.removeAll { $0 == category.rawValue } }; save()
                    })).help(ruleDescription(category))
                }
                Stepper("Startup capacity threshold: \(model.settings.diskThresholdBytes / 1073741824) GiB", value: Binding(get: { Int(model.settings.diskThresholdBytes / 1073741824) }, set: { model.settings.diskThresholdBytes = UInt64($0) * 1073741824; save() }), in: 1...500)
                Text("Published durations, cooldown and recovery rules are listed in Alerts. Disabling a rule stops evaluation; retained events remain until their retention expires or you clear history.").font(.caption).foregroundStyle(.secondary)
            }.disabled(model.settingsLocked)
            Section("Projects, aliases & exclusions") {
                Text("Rename a group or exclude it from saved history in Applications or Projects. Exclusions do not hide current live readings.").font(.callout).foregroundStyle(.secondary)
                ForEach(model.settings.aliases.keys.sorted(), id: \.self) { key in
                    HStack {
                        Text(model.settings.aliases[key] ?? "").font(.callout)
                        Spacer()
                        Button("Remove alias") { model.settings.aliases.removeValue(forKey: key); save() }
                    }
                }
                ForEach(model.settings.excludedApplications.sorted(), id: \.self) { id in
                    HStack { Text(model.alias(id, fallback: id)).lineLimit(1); Spacer(); Button("Include application") { ask(AppModel.exclusion(id, projects: false, excluded: false)) } }
                }
                ForEach(model.settings.excludedProjects.sorted(), id: \.self) { id in
                    HStack { Text(model.alias(id, fallback: URL(fileURLWithPath: id).lastPathComponent)).lineLimit(1); Spacer(); Button("Include project") { ask(AppModel.exclusion(id, projects: true, excluded: false)) } }
                }
                HStack {
                    TextField("Absolute project root boundary", text: $boundary).textFieldStyle(.roundedBorder)
                    Button("Add root") {
                        let url = URL(fileURLWithPath: boundary).standardizedFileURL
                        if boundary.hasPrefix("/") && !model.settings.projectBoundaries.contains(url.path) { model.settings.projectBoundaries.append(url.path); boundary = ""; save() }
                    }.disabled(!boundary.hasPrefix("/") || boundary == "/")
                }
                ForEach(model.settings.projectBoundaries, id: \.self) { path in
                    HStack { Text(path).font(.caption.monospaced()); Spacer(); Button("Remove") { model.settings.projectBoundaries.removeAll { $0 == path }; save() } }
                }
                Text("Root boundaries resolve nested workspace attribution without opening source files. Separate worktree paths remain distinct.").font(.caption).foregroundStyle(.secondary)
            }.disabled(model.settingsLocked)
            Section("Sampling & units") {
                Text("5 seconds in the background; 2 seconds in detail; 10 seconds on battery or elevated thermal state. Sleep, a locked screen and fast user switching stop collection; the time is shown as a gap. Wake starts fresh counter baselines.")
                Text("CPU is shown as a share of this Mac (all logical cores = 100%) and as cores in use (one fully busy core = 1.00). Physical footprint is preferred; RSS fallback is labeled. Memory used is app + wired + compressed memory; memory pressure, not how full memory looks, drives warnings.")
                Text("Local volumes are shown individually; shared APFS capacities are never added. Virtual network interfaces can overlap. GPU, temperatures, per-app I/O and container internals are outside this build's coverage.")
            }.font(.callout)
        }.formStyle(.grouped).disabled(model.settingsLoading)
            .confirmsHistoryDeletion($pendingDeletion, model: model)
            .sheet(isPresented: $showDiagnostics) { DiagnosticsScreen(model: model) }
            .confirmationDialog("Clear app-managed history?", isPresented: $clearConfirm, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { Task { await model.clearHistory() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Measurements, alerts, action records and in-memory caches will be removed. Preferences and aliases remain. This does not erase exports or backups.") }
            .confirmationDialog("Nothing was cleared", isPresented: $model.clearRefused, titleVisibility: .visible) {
                Button("Try Again") { Task { await model.clearHistory() } }
                Button("Delete Everything and Start Over", role: .destructive) { Task { await model.clearHistory(resettingPreferences: true) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("macOS won't give Amid the key to its history, usually because your login Keychain is locked. Unlock it and try again. If it never opens, you can start over instead: that also deletes your names, exclusions and every other setting.") }
    }
}

struct DiagnosticsScreen: View {
    @State private var preview = ""
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Review before exporting").font(.title2.weight(.semibold))
            Text("These are the exact fields in the local JSON export. Aliases may contain names you chose; review them here. Nothing is uploaded.").foregroundStyle(.secondary)
            ScrollView { Text(preview).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .padding(14).background(.background, in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Choose export location…") { model.exportDiagnostics(preview) }.buttonStyle(.borderedProminent)
            }
        }.padding(26).frame(width: 650, height: 580).onAppear { preview = model.diagnosticPreview }
    }
}

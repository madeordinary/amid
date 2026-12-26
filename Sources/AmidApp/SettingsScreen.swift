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
            Text("Amid shows what your coding agents, apps and projects are doing to your Mac. It works offline, without an account.").font(.body)
            Notice(title: localized("What Amid reads"), detail: localized("Which programs run, where they are, the folder each one works in, its CPU and memory, and the ports it opens. Amid never reads your prompts, your code, a program's arguments or environment, passwords or network traffic."), symbol: "hand.raised")
            VStack(alignment: .leading, spacing: 12) {
                Text("How long should Amid keep history?").font(.headline)
                Picker("History duration", selection: $retention) {
                    ForEach(HistoryRetention.allCases, id: \.rawValue) { option in Text(option == .week ? "7 days · recommended" : option.title).tag(option) }
                }.pickerStyle(.segmented).labelsHidden().frame(height: 30)
                Text(retention == .off ? "Amid keeps the last 15 minutes in memory only, and forgets them when you lock the screen or quit." : "History stays on this Mac, encrypted with a key in your Keychain. You can change this or clear it at any time.")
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
                Text("Amid measures nothing before you continue.").font(.caption).foregroundStyle(.secondary)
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
                Picker("Keep history for", selection: Binding(get: { model.settings.retention ?? .week }, set: { choice in ask { $0.retention = choice } })) {
                    ForEach(HistoryRetention.allCases, id: \.rawValue) { option in Text(localized(option.title)).tag(option) }
                }.disabled(model.settingsLocked)
                KeyValue(name: localized("Space used, encrypted"), value: bytes(UInt64(model.storageBytes)))
                Toggle("Pause monitoring", isOn: Binding(get: { model.paused }, set: { _ in model.togglePause() })).disabled(model.settingsLocked)
                HStack {
                    Button("Clear History…", role: .destructive) { clearConfirm = true }
                    Button("Preview diagnostics…") { showDiagnostics = true }
                }
                Text("Clearing deletes measurements, alerts and records of what you stopped. Your settings and the names you chose stay. It can't reach files you exported, backups or macOS crash reports.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Appearance & startup") {
                Picker("Menu bar metric", selection: $model.settings.numericMenuMetric) {
                    Text("Icon only").tag("none"); Text("CPU").tag("cpu"); Text("Memory used").tag("memory"); Text("CPU and memory used").tag("both")
                }.onChange(of: model.settings.numericMenuMetric) { _, _ in save() }
                Toggle("Launch at login", isOn: Binding(get: { model.settings.launchAtLogin }, set: { enabled in Task { await model.launchAtLogin(enabled) } }))
                Toggle("Deliver macOS notifications", isOn: Binding(get: { model.settings.notificationsEnabled }, set: { enabled in Task { await model.notifications(enabled) } }))
                Text("Alerts still show in Amid when notifications are off.").font(.caption).foregroundStyle(.secondary)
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
                Toggle("Keep the display on too", isOn: Binding(get: { model.settings.keepAwakeDisplay }, set: { model.setKeepAwakeDisplay($0) }))
                if model.hasBattery {
                    Picker("Stop at battery level", selection: Binding(get: { model.settings.keepAwakeBatteryFloor }, set: { model.setKeepAwakeBatteryFloor($0) })) {
                        ForEach(Array(stride(from: KeepAwakePolicy.batteryFloors.lowerBound, through: KeepAwakePolicy.batteryFloors.upperBound, by: 10)), id: \.self) { floor in
                            Text(verbatim: (Double(floor) / 100).formatted(.percent.precision(.fractionLength(0)))).tag(floor)
                        }
                    }
                }
                Text("Start it from the menu bar panel, Overview or Agents. It ends when you quit Amid.").font(.callout).foregroundStyle(.secondary)
                Text(verbatim: keepAwakeLimits(hasBattery: model.hasBattery, floor: model.settings.keepAwakeBatteryFloor, display: model.settings.keepAwakeDisplay)).font(.caption).foregroundStyle(.secondary)
            }.disabled(model.settingsLocked)
            Section("Alert rules") {
                ForEach(AlertCategory.allCases, id: \.rawValue) { category in
                    Toggle(localized(category.title), isOn: Binding(get: { model.settings.alertEnabledRules.contains(category.rawValue) }, set: { enabled in
                        if enabled { model.settings.alertEnabledRules.append(category.rawValue) }
                        else { model.settings.alertEnabledRules.removeAll { $0 == category.rawValue } }; save()
                    })).help(ruleDescription(category))
                }
                Stepper("Alert when the startup disk has less than \(model.settings.diskThresholdBytes / 1073741824) GB free", value: Binding(get: { Int(model.settings.diskThresholdBytes / 1073741824) }, set: { model.settings.diskThresholdBytes = UInt64($0) * 1073741824; save() }), in: 1...500)
                Text("The Alerts screen explains each one. Turning one off keeps the alerts you already have.").font(.caption).foregroundStyle(.secondary)
            }.disabled(model.settingsLocked)
            Section("Names, exclusions and project folders") {
                Text("Rename an app or project, or exclude it from saved history, in Applications or Projects. What you exclude still shows while it runs.").font(.callout).foregroundStyle(.secondary)
                ForEach(model.settings.aliases.keys.sorted(), id: \.self) { key in
                    HStack {
                        Text(model.settings.aliases[key] ?? "").font(.callout)
                        Spacer()
                        Button("Remove name") { model.settings.aliases.removeValue(forKey: key); save() }
                    }
                }
                ForEach(model.settings.excludedApplications.sorted(), id: \.self) { id in
                    HStack { Text(model.alias(id, fallback: id)).lineLimit(1); Spacer(); Button("Include application") { ask(AppModel.exclusion(id, projects: false, excluded: false)) } }
                }
                ForEach(model.settings.excludedProjects.sorted(), id: \.self) { id in
                    HStack { Text(model.alias(id, fallback: URL(fileURLWithPath: id).lastPathComponent)).lineLimit(1); Spacer(); Button("Include project") { ask(AppModel.exclusion(id, projects: true, excluded: false)) } }
                }
                HStack {
                    TextField("Full path of a project folder", text: $boundary).textFieldStyle(.roundedBorder)
                    Button("Add folder") {
                        let url = URL(fileURLWithPath: boundary).standardizedFileURL
                        if boundary.hasPrefix("/") && !model.settings.projectBoundaries.contains(url.path) { model.settings.projectBoundaries.append(url.path); boundary = ""; save() }
                    }.disabled(!boundary.hasPrefix("/") || boundary == "/")
                }
                ForEach(model.settings.projectBoundaries, id: \.self) { path in
                    HStack { Text(path).font(.caption.monospaced()); Spacer(); Button("Remove") { model.settings.projectBoundaries.removeAll { $0 == path }; save() } }
                }
                Text("Add a folder when Amid groups a project inside another one too broadly. Amid doesn't open the files in it.").font(.caption).foregroundStyle(.secondary)
            }.disabled(model.settingsLocked)
            Section("How Amid measures") {
                Text("Every 5 seconds, every 2 while you look at Amid, and every 10 on battery or when your Mac is hot. It stops while your Mac sleeps, is locked or shows another user, and History shows a break.")
                Text("100% CPU means every core of this Mac is busy. Memory used is app, wired and compressed memory together. Memory pressure, not how full memory looks, decides when Amid warns you.")
                Text("Amid doesn't measure the GPU, temperatures, disk or network use per app, or what runs inside a container.")
            }.font(.callout)
        }.formStyle(.grouped).disabled(model.settingsLoading)
            .task { await model.matchSystemSettings() }
            .confirmsHistoryDeletion($pendingDeletion, model: model)
            .sheet(isPresented: $showDiagnostics) { DiagnosticsScreen(model: model) }
            .confirmationDialog("Clear history?", isPresented: $clearConfirm, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { Task { await model.clearHistory() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This deletes all measurements, alerts and records of what you stopped. Your settings and the names you chose stay. Exports and backups are not touched.") }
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
            Text("This is exactly what the exported file contains, including names you chose. Nothing is uploaded.").foregroundStyle(.secondary)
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

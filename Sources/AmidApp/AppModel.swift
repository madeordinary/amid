import SwiftUI
import AppKit
import Observation
import AmidCore
import ServiceManagement

@MainActor @Observable
final class AppModel {
    var destination: Destination = .overview { didSet { if destination != oldValue { historySelectionChanged(); if destination == .overview { updateOverviewPresentation() } } } }
    var snapshot = Snapshot.empty {
        didSet {
            let attention = snapshot.availability == .available && [.warning, .critical].contains(snapshot.system.memory.pressure)
            if pressureAttention != attention { pressureAttention = attention }
            // Equatable and set only on change, so the icon-only menu bar label is not invalidated every sample.
            let pressureText = memoryPressureLabel(snapshot.system.memory.pressure, availability: snapshot.availability)
            if menuPressureText != pressureText { menuPressureText = pressureText }
        }
    }
    private(set) var menuPressureText = localized("Unavailable")
    /// Running agents and what ended ones left behind; live only, never saved.
    private(set) var agents = AgentActivity()
    @ObservationIgnored var agentTracker = AgentTracker()
    let keepAwake: KeepAwakeController
    /// What was running when it was hidden, until Amid quits. An ended agent never comes back under the same ID.
    private var dismissedLeftovers: [String: (processes: Set<ProcessIdentity>, ports: Set<UInt16>)] = [:]
    var leftovers: [AgentLeftover] { agents.leftovers.filter { !isDismissed($0) } }
    /// Still running, and hidden because the person chose to keep it.
    var keptLeftovers: [AgentLeftover] { agents.leftovers.filter(isDismissed) }
    func showKeptLeftovers() { dismissedLeftovers = [:] }
    var cleanupListText: String {
        cleanupList(leftovers: leftovers, kept: keptLeftovers, sessions: agents.sessions, applications: applications, now: snapshot.timestamp) { settings.excludedProjects.contains($0) ? nil : agentName($0) }
    }
    /// What stayed can go on to open another port or start something that stays too, and nobody has seen that yet.
    private func isDismissed(_ leftover: AgentLeftover) -> Bool {
        guard let seen = dismissedLeftovers[leftover.id] else { return false }
        return leftover.processes.allSatisfy { process in
            process.endpoints.allSatisfy { seen.ports.contains($0.port) }
                && (seen.processes.contains(process.identity) || (-60..<AgentTracker.grace).contains(snapshot.timestamp.timeIntervalSince(process.identity.startDate)))
        }
    }
    /// What an ended agent left running that this exact process is part of, hidden or not.
    func leftover(holding process: ProcessSample) -> AgentLeftover? { agents.leftovers.first { $0.processes.contains { $0.identity == process.identity } } }
    func session(holding process: ProcessSample) -> AgentSession? { agents.sessions.first { $0.processes.contains { $0.identity == process.identity } } }
    /// Whether a review is worth offering. The controller validates the exact process, path and running code.
    func canReviewStop(_ process: ProcessSample) -> Bool {
        if URL(fileURLWithPath: process.executable).lastPathComponent == "AmidFixture" || SupportedServerBuilds.canReview(executablePath: process.executable) { return true }
        if case .eligible = DeclaredServerEligibility.evaluate(process: process, snapshot: snapshot, leftByAgent: leftover(holding: process) != nil) { return true }
        return false
    }
    private func forgetAgents() { agentTracker.reset(); dismissedLeftovers = [:]; selectedAgentID = nil }
    /// With history Off nothing may outlive a lock. Notifications name apps, so they go too; one still on its way is dropped when it arrives.
    func forgetWithoutHistory() {
        forgetAgents(); AppIcons.shared.forget(); selectedProcess = nil; stopTarget = nil; selectedGroupID = nil; historyEntity = "system"
        notificationEpoch += 1; notifier?.withdrawAll(); dismissedAlertIDs.removeAll(); alertEvents = []
        invalidateHistoryPresentation()
    }
    @ObservationIgnored private var suspensionWork: Task<Void, Never>?
    func dismissLeftover(_ id: String) {
        guard let leftover = agents.leftovers.first(where: { $0.id == id }) else { return }
        dismissedLeftovers[id] = (Set(leftover.processes.map(\.identity)), Set(leftover.listeners.map(\.port)))
    }
    /// Tests show made-up agents without sampling this Mac.
    func showAgentsForTesting(_ activity: AgentActivity, applications groups: [ResourceGroup] = [], projects folders: [ResourceGroup] = []) { agents = activity; applications = groups; projects = folders }
    var selectedAgentID: String?
    /// Counts Command-F; the screen in front answers it.
    private(set) var searchRequest = 0
    func requestSearch() { searchRequest += 1 }
    /// The shortest range that still shows when it began.
    func openHistory(_ entity: String, since start: Date, now: Date = Date()) {
        historyHours = [1.0, 24, 168].first { now.timeIntervalSince(start) < $0 * 3600 * 0.9 } ?? 720
        historyEntity = entity; destination = .history
    }
    /// False while paused or without a new reading: what is on screen is then the last known state, not what is happening now.
    var readingsAreLive: Bool { !paused && !resuming && !readingsAreLate && snapshot.availability == .available }
    /// No new reading for much longer than usual, as when this Mac is too busy. Changes only when that does.
    private(set) var readingsAreLate = false
    @ObservationIgnored private var lateWatch: Task<Void, Never>?
    private var lateAfter: TimeInterval { max(30, cadence * 3) }
    func checkReadingAge(now: Date = Date()) {
        // One still to come is from before the clock was set back, and says nothing about its age.
        let late = lastRefresh.map { !(-5...lateAfter).contains(now.timeIntervalSince($0)) } ?? false
        if readingsAreLate != late { readingsAreLate = late; updateOverviewPresentation() }
    }
    /// On its own, because a reading that never comes can't say that it is late.
    private func watchReadingAge() {
        lateWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.checkReadingAge()
                let left = self.lastRefresh.map { self.lateAfter - Date().timeIntervalSince($0) } ?? self.lateAfter
                // Never longer, also when the clock was set back and the last reading seems to be still to come.
                try? await Task.sleep(for: .seconds(max(5, min(self.lateAfter, left) + 1)), tolerance: .seconds(2))
            }
        }
    }
    /// After a pause, until the first new reading: what is on screen is still from before.
    private var resuming = false
    /// Read only once monitoring was chosen, because Amid promises to measure nothing before that.
    var hasBattery: Bool { settings.retention != nil && keepAwake.hasBattery }
    var awaitingFirstSample: Bool { !paused && !sleeping && !locked && !clearingHistory && lastRefresh == nil }
    /// Every running agent, the one that started first on top.
    var agentRows: [AgentRow] { agents.sessions.map { AgentRow($0, name: agentName($0.projectPath), now: snapshot.timestamp) } }
    /// Counts openings from elsewhere, which must not land behind a search that hides the agent.
    private(set) var agentNavigationRevision = 0
    /// The tab of the Agents screen in front: the running ones, or what ended ones left.
    var showsLeftRunning = false
    func openAgent(_ id: String?) {
        showsLeftRunning = agents.leftovers.contains { $0.id == id }
        if let id, !showsLeftRunning { selectedAgentID = id }
        destination = .agents; agentNavigationRevision += 1
    }
    func agentName(_ projectPath: String?) -> String {
        projectPath.map { alias($0, fallback: URL(fileURLWithPath: $0).lastPathComponent) } ?? localized("No project")
    }
    func holderName(_ holder: MemoryHolder) -> String {
        if case .application(let id) = holder.kind { return displayName(id, fallback: holder.title) }
        return holder.title
    }
    func startKeepAwake(_ choice: KeepAwakeChoice) {
        guard !settingsLocked, !clearingHistory, !quitting else { return }
        keepAwake.start(choice, batteryFloor: settings.keepAwakeBatteryFloor, display: settings.keepAwakeDisplay)
    }
    /// Until the next time the clock reads the hour and minute of `time`.
    func startKeepAwake(untilTimeOf time: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        guard let hour = parts.hour, let minute = parts.minute, let end = KeepAwakeSession.until(hour: hour, minute: minute, after: Date()) else { return }
        startKeepAwake(until: end)
    }
    func extendKeepAwake() { if let end = keepAwake.endsAt { startKeepAwake(until: end.addingTimeInterval(3600)) } }
    private func startKeepAwake(until end: Date) {
        guard !settingsLocked, !clearingHistory, !quitting else { return }
        keepAwake.start(until: end, batteryFloor: settings.keepAwakeBatteryFloor, display: settings.keepAwakeDisplay)
    }
    func setKeepAwakeDisplay(_ on: Bool) {
        guard !settingsLocked else { return }
        settings.keepAwakeDisplay = on
        Task { await saveSettings() }
    }
    func setKeepAwakeBatteryFloor(_ floor: Int) {
        guard !settingsLocked else { return }
        settings.keepAwakeBatteryFloor = floor
        Task { await saveSettings() }
    }
    var settings = HistorySettings() {
        didSet {
            settingsRevision += 1
            if settings.retention != oldValue.retention { readingEpoch += 1 }
            // A running session follows them however they change.
            if settings.keepAwakeDisplay != oldValue.keepAwakeDisplay || settings.keepAwakeBatteryFloor != oldValue.keepAwakeBatteryFloor {
                keepAwake.update(batteryFloor: settings.keepAwakeBatteryFloor, display: settings.keepAwakeDisplay)
            }
            // At once: a notification already on its way may name what was just excluded.
            if settings.excludedApplications != oldValue.excludedApplications || settings.excludedProjects != oldValue.excludedProjects { notificationEpoch += 1 }
            if settings.retention != oldValue.retention || settings.excludedApplications != oldValue.excludedApplications || settings.excludedProjects != oldValue.excludedProjects { invalidateHistoryPresentation(); markHistoryPresentationPending() }
            // A Stop preview names its project from the roots it was made with; new roots need a new preview, saved or not.
            // While saved settings load, measuring waits for the alert rules and exclusions that come with them.
            if settings.projectBoundaries != oldValue.projectBoundaries { let loading = settingsLoading; Task { await actions.resetObservation(); if !loading { await refreshNow() } } }
        }
    }
    // Only the selected retained entity/range; never a full archive copy.
    var aggregates: [HistoryAggregate] = []
    var retainedHistoryNames: [String: String] = ["system": "System"]
    var inspectorHistoryPoints: [HistoryAggregate] = []
    var inspectorHistoryEntity: String?
    var historyQueryError: String?
    var inspectorHistoryError: String?
    private(set) var historyQueryPending = false
    private(set) var inspectorHistoryPending = false
    private var historyPresentationEpoch = 0
    private var historyRequestRevision = 0
    private var inspectorRequestRevision = 0
    private var quitting = false
    var recentHistoryPoints: [HistoryAggregate] = []
    var recentHistoryNames: [String: String] = ["system": "System"]
    var memoryHistoryRevision = 0
    var alertEvents: [AlertEvent] = []
    var storageBytes = 0
    var shortenedByCap = false
    /// Transient UI failure (notifications, login item, export, benchmark report). Cleared only by the user or a retry.
    var error: String?
    /// Encrypted-history failure reported by the store; its recovery is "Retry history access".
    private(set) var storeError: String?
    /// False when saved history cannot be read. With `storeError` set and this true, only saving fails.
    private(set) var storeReadable = true
    func dismissError() { error = nil }
    var showOnboarding = false
    var groupNavigationRevision = 0
    func openGroup(_ id: String, projects: Bool) {
        destination = projects ? .projects : .applications
        selectedGroupID = id
        groupNavigationRevision += 1
    }
    var selectedGroupID: String? { didSet { if selectedGroupID != oldValue { historySelectionChanged() } } }
    var selectedProcess: ProcessSample?
    /// The server whose Stop is being reviewed from a list.
    var stopTarget: ProcessSample?
    var historyEntity = "system" { didSet { if historyEntity != oldValue { historySelectionChanged() } } }
    var historyHours = 24.0 { didSet { if historyHours != oldValue { historySelectionChanged() } } }
    let benchmarkPresentationMode = GUIBenchmarkEvidence.presentationMode(arguments: CommandLine.arguments)
    var shouldSuppressHiddenOverview: Bool {
        benchmarkPresentationMode.suppressesOverview(windowVisible: fullWindowVisible, isOverview: destination == .overview)
    }
    private(set) var overviewPresentation = OverviewPresentation()
    private var overviewSourceCleared = false
    /// False once the menu bar panel has closed. SwiftUI makes the panel when it first opens.
    var menuPanelVisible = true
    var fullWindowVisible = false {
        didSet {
            if fullWindowVisible != oldValue {
                invalidateHistoryPresentation()
                if fullWindowVisible { updateOverviewPresentation(); markHistoryPresentationPending(); Task { await refreshHistoryPresentation() } }
            }
        }
    }
    func updateOverviewPresentation(now: Date = Date()) {
        // Ranking every group is Overview's cost; other destinations and a hidden window skip it.
        guard fullWindowVisible, destination == .overview else { return }
        guard !overviewSourceCleared, !locked, !sleeping, !clearingHistory, now.timeIntervalSince(snapshot.timestamp) <= 900 else {
            overviewPresentation = OverviewPresentation(); return
        }
        overviewPresentation = OverviewPresentation(snapshot: snapshot, applications: applications, projects: projects, agents: agentRows, leftovers: leftovers, live: readingsAreLive)
    }
    func expireOverviewPresentation(now: Date = Date()) {
        if let timestamp = overviewPresentation.timestamp, now.timeIntervalSince(timestamp) > 900 {
            overviewPresentation = OverviewPresentation()
        }
    }
    var overviewStatusTitle: String {
        if settingsUnknown { return localized("Saved history is unavailable") }
        if settings.retention == nil { return localized("Awaiting your choice") }
        if locked { return localized("Session locked") }
        if sleeping { return localized("Sleeping") }
        if paused { return localized("Monitoring paused") }
        if resuming { return localized("Resuming") }
        let system = overviewPresentation.system
        let presentedCadence = SamplingPolicy.cadence(detailVisible: detailVisible, onBattery: system.battery?.onBattery == true, thermal: system.thermalState)
        if readingsAreLate || overviewPresentation.timestamp.map({ Date().timeIntervalSince($0) > max(30, presentedCadence * 3) }) ?? false { return localized("Sample stale") }
        return overviewPresentation.availability == .available ? localized("Monitoring locally") : localized("Measurements unavailable")
    }
    var detailVisible: Bool { fullWindowVisible && (destination != .overview || selectedProcess != nil) }
    private var sessionInactive = false
    private var screenLocked = false
    private var generation = 0
    /// Changes when a reading under way must be dropped and nothing else: what it holds was just forgotten, or it began
    /// under another choice of history.
    @ObservationIgnored private var readingEpoch = 0
    @ObservationIgnored private var clears = 0
    /// Changes on pause, lock, sleep, Clear and quit. A Stop review made before then is over, however soon that is undone.
    var observationID: Int { generation }
    /// A confirmed Stop is under way or its result is on screen, so the window it is in stays.
    @ObservationIgnored var holdsStopResult = false
    private var settingsRevision = 0
    private var savingSettings = false
    // True while saved settings load; the draft holds only defaults until importSavedSettings().
    private(set) var settingsLoading = false
    /// Saved settings exist but can't be read, so nothing may be chosen or sampled in their place: they may exclude something.
    var settingsUnknown: Bool { settings.retention == nil && !storeReadable }
    var settingsLocked: Bool { settingsLoading || settingsUnknown }
    private(set) var clearingHistory = false
    var sleeping = false
    var locked: Bool { sessionInactive || screenLocked }
    var busy = false
    let isVerification: Bool
    private let seedRequest: VerificationHistorySeedRequest
    private var verificationStartupFailed = false
    private var verificationSeedEvidence: GUIBenchmarkEvidence.HistorySeed?
    /// A verification seed failure is fatal for this launch: no retry is offered.
    var storeErrorRecoverable: Bool { !verificationStartupFailed }
    private let verificationOwnedServer = AppModel.verificationOwnedServerPath(arguments: CommandLine.arguments)
    nonisolated static func verificationOwnedServerPath(arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "--verification-owned-server"), arguments.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: arguments[index + 1]).resolvingSymlinksInPath().path
    }
    nonisolated static func matchesVerificationOwnedServer(executable: String, expected: String?) -> Bool {
        guard let expected else { return false }
        return URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: expected).resolvingSymlinksInPath().path
    }
    var verificationColorScheme: ColorScheme? { isVerification && CommandLine.arguments.contains("--light-appearance") ? .light : nil }
    private let isPerformanceVerification: Bool
    private var benchmarkTask: Task<Void, Never>?
    private var benchmarkSession: GUIBenchmarkSession?
    private var pipelineProfile: AppPipelineProfile?
    // Counters every sample; path, working directory, project and ports refresh per process. Stop validation keeps full reads.
    private let sampler = Sampler(mode: .incremental())
    let alerts = AlertEngine()
    let actions = ActionController(adapters: bundledFixtureAdapters())
    private var store: HistoryStore?
    private var started = false
    private var loop: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var dismissedAlertIDs: Set<UUID> = []
    /// The last sample whose 15 minutes ran out with history Off, so its traces are forgotten once.
    private var forgottenSample: Date?
    private var lastRefresh: Date? { didSet { checkReadingAge() } }
    /// Update checks and installs. The updater is created on first use and never for verification launches.
    private(set) var updateStatus: UpdateStatus
    private let makeUpdater: (@MainActor () -> (any UpdateService)?)?
    private var updater: (any UpdateService)?
    private let updateDefaults: UserDefaults
    private let notifier: (any AlertNotifier)?
    /// Replaced when alerts are cleared or purged, so a notification still being delivered is withdrawn.
    private(set) var notificationEpoch = 0
    static let lastUpdateAttemptKey = "AmidLastUpdateCheckAttempt"
    static let offeredUpdateKey = "AmidOfferedUpdate"
    static let skippedUpdateKey = "AmidSkippedUpdate"
    /// The update a check found, kept apart from the latest check's status: a failed or cancelled operation never hides it.
    private(set) var updateOffer: UpdateOffer?
    /// The build the person skipped. The weekly check cannot see it, so it is not reported as "up to date".
    private var skippedUpdate: UpdateOffer?
    private let currentBuild: String?
    private let releaseChannel: String?
    private var lastCheckUserInitiated = true
    private var stopsInFlight = 0
    /// The observation generation a quit replaced, so a Stop already under way can still record its result.
    private var quitFromGeneration: Int?
    var updatesSupported: Bool { makeUpdater != nil }
    init(store: HistoryStore? = nil, arguments: [String] = CommandLine.arguments,
         updateService: (@MainActor () -> (any UpdateService)?)? = nil, notifier: (any AlertNotifier)? = nil, updateDefaults: UserDefaults = .standard,
         keepAwake: KeepAwakeController? = nil,
         currentBuild: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
         releaseChannel: String? = Bundle.main.object(forInfoDictionaryKey: "AmidReleaseChannel") as? String) {
        self.store = store
        self.keepAwake = keepAwake ?? KeepAwakeController()
        let verification = arguments.contains("--verification") || arguments.contains("--performance-verification")
        makeUpdater = verification ? nil : updateService
        // A verification launch shares the installed app's identity, so it must not touch that app's notifications.
        self.notifier = verification ? nil : notifier
        updateStatus = verification || updateService == nil ? .unavailable : .idle
        self.updateDefaults = updateDefaults
        self.currentBuild = currentBuild
        self.releaseChannel = releaseChannel
        isVerification = arguments.contains("--verification") || arguments.contains("--performance-verification")
        isPerformanceVerification = arguments.contains("--performance-verification")
        seedRequest = VerificationHistorySeedRequest.parse(arguments: arguments)
        // Verification-only screen selection, so screenshots need no UI automation permission.
        if isVerification, let index = arguments.firstIndex(of: "--verification-destination"), arguments.indices.contains(index + 1),
           let requested = Destination(rawValue: arguments[index + 1]) { destination = requested }
        if isVerification, let index = arguments.firstIndex(of: "--verification-render-panel"), arguments.indices.contains(index + 1),
           arguments[index + 1].hasPrefix("/") { panelRenderPath = arguments[index + 1] }
        // A found or skipped update is remembered across restarts, offline, until this build reaches it. One saved by a
        // build on another channel is dropped: this build's feed might not offer it.
        if makeUpdater != nil {
            updateOffer = restoredOffer(Self.offeredUpdateKey)
            skippedUpdate = restoredOffer(Self.skippedUpdateKey)
            if let offer = updateOffer { updateStatus = .available(version: offer.version, build: offer.build) }
            else if let skipped = skippedUpdate { updateStatus = .skipped(version: skipped.version, build: skipped.build) }
        }
    }
    /// Verification-only: an absolute PNG path the menu panel is rendered to after a few samples.
    private(set) var panelRenderPath: String?
    private var panelRendered = false
    /// Renders the menu panel off screen once, after the third accepted sample. Verification builds only.
    private func renderPanelIfRequested() {
        guard let path = panelRenderPath, !panelRendered, refreshCount >= 3 else { return }
        panelRendered = true
        let renderer = ImageRenderer(content: MenuPanel(model: self).background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }
    private var refreshCount = 0
    private func failVerificationStartup() {
        verificationStartupFailed = true
        store = nil
        showOnboarding = false
        storeReadable = false
        storeError = "Verification history seed was invalid or unavailable; startup stopped."
    }
    var paused: Bool { settings.paused }
    private(set) var applications: [ResourceGroup] = []
    private(set) var projects: [ResourceGroup] = []
    private(set) var pressureAttention = false
    /// Alerts still being observed. Interrupted ones stay listed in Alerts, but nothing says they are happening now.
    var openAlertCount: Int { alertEvents.filter { $0.recoveredAt == nil && !$0.observationSuspended }.count }
    var statusTitle: String {
        if settingsUnknown { return localized("Saved history is unavailable") }
        if settings.retention == nil { return localized("Awaiting your choice") }
        if locked { return localized("Session locked") }
        if sleeping { return localized("Sleeping") }
        if paused { return localized("Monitoring paused") }
        if resuming { return localized("Resuming") }
        if readingsAreLate || lastRefresh.map({ Date().timeIntervalSince($0) > lateAfter }) ?? false { return localized("Sample stale") }
        if snapshot.availability == .available { return localized("Monitoring locally") }
        return localized("Measurements unavailable")
    }
    var cadence: Double {
        SamplingPolicy.cadence(detailVisible: detailVisible, onBattery: snapshot.system.battery?.onBattery == true, thermal: snapshot.system.thermalState)
    }
    /// What was last measured is not what is happening now.
    private var numbersAreOld: Bool { resuming || readingsAreLate }
    /// Menu bar text: whole numbers that don't jitter, never a status word. Pressure is carried by the icon.
    var menuTitle: String {
        // Check the preference first: icon-only mode must not observe the per-sample snapshot.
        let metric = settings.numericMenuMetric
        guard ["cpu", "memory", "both"].contains(metric) else { return "" }
        // The last numbers are not current while paused, or when no new ones come.
        guard !paused, !numbersAreOld else { return "—" }
        // A cleared snapshot (sleep, lock, pause expiry) has no readings, so both fall back to a dash.
        let memory = { self.snapshot.system.memory.used.map(bytes) ?? "—" }
        let cpu = { compactPercent(self.snapshot.system.cpuPercent) }
        switch metric {
        case "cpu": return cpu()
        case "memory": return memory()
        default: return cpu() + " · " + memory()
        }
    }
    /// Paused, macOS reporting warning or critical memory pressure (the panel names the level), or kept awake.
    var menuSymbol: String {
        paused ? "pause.circle" : pressureAttention && !numbersAreOld ? "exclamationmark.triangle" : keepAwake.session != nil ? "cup.and.saucer.fill" : "circle.hexagongrid"
    }
    /// Spoken menu bar value: the shown numbers plus the pressure level, so VoiceOver never depends on the icon.
    var menuAccessibilityValue: String {
        let awake = keepAwake.session == nil ? "" : ". " + awakeText(keepAwake)
        guard !paused else { return localized("Monitoring paused") + awake }
        guard !numbersAreOld else { return (resuming ? localized("Resuming") : localized("Sample stale")) + awake }
        let pressure = localizedFormat("Memory pressure %@", menuPressureText)
        let title = menuTitle
        return (title.isEmpty ? pressure : title + ". " + pressure) + awake
    }
    /// Alias first, then a readable name for well-known shared services, then the observed name.
    func displayName(_ id: String, fallback: String) -> String { settings.aliases[id] ?? friendlyGroupName(fallback) }
    var coverageDescription: String { localizedFormat("%ld processes read, %ld that macOS keeps private or that just ended", snapshot.processes.count, snapshot.inaccessibleCount) }
    var cadenceDescription: String {
        guard let lastRefresh else { return localized("No sample yet") }
        return localizedFormat("Updated %@, every %@ s", lastRefresh.formatted(date: .omitted, time: .standard), snapshot.cadence.formatted(.number.precision(.fractionLength(0...1))))
    }
    func alias(_ id: String, fallback: String) -> String { settings.aliases[id] ?? fallback }
    func historyDisplayName(entityID: String, fallback: String) -> String {
        if entityID == "system" { return localized("System") }
        if entityID == "other" { return localized("Other quiet processes") }
        let rawID = String(entityID.dropFirst(entityID.hasPrefix("app:") ? 4 : entityID.hasPrefix("project:") ? 8 : 0))
        return settings.aliases[entityID] ?? settings.aliases[rawID] ?? friendlyGroupName(fallback)
    }
    static var historyDirectory: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Amid", isDirectory: true) }
    func start() async {
        guard !started, !quitting else { return }; started = true
        settingsLoading = true
        // Observe sleep, lock and session changes before any await, so a lock during loading is never missed.
        installLifecycleObservers()
        // Launching into a locked or switched-out session must not sample until macOS reports unlock or return.
        // "CGSSessionScreenIsLocked" is read from the public session dictionary; when absent the screen is unlocked.
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            if session[kCGSessionOnConsoleKey as String] as? Bool == false { sessionInactive = true }
            if session["CGSSessionScreenIsLocked"] as? Bool == true { screenLocked = true }
        }
        let directory: URL
        if case .invalid = seedRequest { failVerificationStartup(); return }
        if case let .configured(source, hash) = seedRequest {
            directory = URL(fileURLWithPath: "/private/tmp/amid-ui-verification-seeded-\(UUID().uuidString)", isDirectory: true)
            do {
                let imported = try await Task.detached {
                    try VerificationHistorySeed.importStore(from: source, to: directory, expectedManifestSHA256: hash, verificationMode: true)
                }.value
                store = imported.store
                await imported.store.load()
                let loaded = await imported.store.metadata()
                guard loaded.error == nil else { failVerificationStartup(); return }
                verificationSeedEvidence = GUIBenchmarkEvidence.HistorySeed(provenance: imported.summary, actualLoadedAggregates: loaded.aggregateCount)
            } catch { failVerificationStartup(); return }
        } else if isVerification {
            directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("amid-ui-verification-\(ProcessInfo.processInfo.processIdentifier)")
            store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        } else {
            directory = Self.historyDirectory
            store = HistoryStore(directory: directory)
        }
        if verificationSeedEvidence == nil { await store?.load() }
        guard !quitting else { return }
        await importSavedSettings()
        // A quit that began while loading must not install anything that samples.
        guard !quitting else { return }
        await configureAlerts()
        await restoreAlerts()
        guard !quitting else { return }
        if isPerformanceVerification,
           let index = CommandLine.arguments.firstIndex(of: "--benchmark-retention"),
           CommandLine.arguments.indices.contains(index + 1),
           let choice = HistoryRetention(rawValue: CommandLine.arguments[index + 1]) {
            // Explicit test-run choice; never inferred for a normal launch.
            await acceptHistory(choice)
        }
        // A quit that began during startup must not leave a benchmark or sampling loop behind.
        guard !quitting else { return }
        if settings.retention != nil { startRequestedBenchmark() }
        watchReadingAge()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refresh()
                let wait = self.cadence
                // A 10% tolerance lets macOS coalesce this wakeup with others; the actual cadence is still measured and shown.
                do { try await Task.sleep(for: .seconds(wait), tolerance: .seconds(wait * 0.1)) } catch { break }
            }
        }
    }
    /// Refresh Now, and new project folders: paths, folders and ports are read again too, not only CPU and memory.
    func refreshNow() async { await sampler.rereadDetails(); await refresh() }
    func refresh() async {
        // After quit begins the store has been flushed and its RAM cleared; nothing may sample or ingest again.
        guard !verificationStartupFailed, !quitting else { return }
        checkForUpdatesIfDue()
        let expiryToken = pipelineProfile?.begin(.expiry)
        await expireMemoryHistory()
        await actions.expirePreviews()
        pipelineProfile?.end(expiryToken)
        // Quit may have begun during the expiry awaits; from here to the generation capture nothing suspends.
        guard settings.retention != nil, !quitting, !paused, !sleeping, !locked, !busy, !clearingHistory else { return }
        let activeGeneration = generation, activeEpoch = readingEpoch
        func isCurrent() -> Bool { activeGeneration == generation && activeEpoch == readingEpoch && !sleeping && !locked && !paused }
        busy = true
        defer { busy = false }
        let requestedCadence = cadence
        let collectionToken = pipelineProfile?.begin(.collection)
        var collected: Snapshot
        if pipelineProfile?.isMeasuring == true {
            let result = await sampler.profiledSample(cadence: requestedCadence, projectBoundaries: settings.projectBoundaries, followingFolders: !settings.excludedProjects.isEmpty)
            collected = result.snapshot
            pipelineProfile?.recordCollectionThread(result.measurement)
            pipelineProfile?.recordSamplerBreakdown(result.breakdown)
        } else { collected = await sampler.sample(cadence: requestedCadence, projectBoundaries: settings.projectBoundaries, followingFolders: !settings.excludedProjects.isEmpty) }
        pipelineProfile?.end(collectionToken)
        guard activeGeneration == generation, !sleeping, !locked, !paused else { await sampler.resetBaselines(); return }
        collected.expectedCadence = requestedCadence
        if let lastRefresh { collected.cadence = collected.timestamp.timeIntervalSince(lastRefresh) }
        if isVerification && !isPerformanceVerification {
            collected.processes = collected.processes.filter {
                $0.identity.pid == ProcessInfo.processInfo.processIdentifier || ["Amid", "AmidFixture", "amid-probe"].contains($0.name)
                    || Self.matchesVerificationOwnedServer(executable: $0.executable, expected: verificationOwnedServer)
            }
            collected.enumeratedCount = collected.processes.count; collected.inaccessibleCount = 0
            collected.notes.append("Verification display filters process metadata to Amid executables and an explicitly named owned test server.")
        }
        let acceptedSnapshot = collected
        let groupingToken = pipelineProfile?.begin(.grouping)
        let groups = await Task.detached(priority: .utility) { [agentTracker] in
            var tracker = agentTracker
            let activity = tracker.observe(acceptedSnapshot)
            return (ResourceGroup.applications(acceptedSnapshot), ResourceGroup.projects(acceptedSnapshot), activity, tracker)
        }.value
        pipelineProfile?.end(groupingToken)
        guard isCurrent() else { return }
        let publicationToken = pipelineProfile?.begin(.publication)
        if resuming { resuming = false }
        snapshot = collected
        applications = groups.0; projects = groups.1; agents = groups.2; agentTracker = groups.3
        lastRefresh = collected.timestamp
        overviewSourceCleared = false
        updateOverviewPresentation()
        pipelineProfile?.end(publicationToken)
        let ingestToken = pipelineProfile?.begin(.historyIngest)
        if pipelineProfile?.isMeasuring == true {
            if let threadReport = await store?.profiledIngest(collected, applications: groups.0, projects: groups.1) { pipelineProfile?.recordIngestionThread(threadReport) }
        } else { await store?.ingest(collected, applications: groups.0, projects: groups.1) }
        pipelineProfile?.end(ingestToken)
        let lead = await store?.clockLead(at: collected) ?? 0
        guard isCurrent() else { return }
        let alertsToken = pipelineProfile?.begin(.alerts)
        let observedEpoch = notificationEpoch
        let events = await alerts.evaluate(collected, applications: groups.0, sessions: groups.2.sessions, lead: lead)
        pipelineProfile?.end(alertsToken)
        guard isCurrent() else { return }
        let recordToken = pipelineProfile?.begin(.alertRecord)
        let recorded = await store?.recordAlerts(events) ?? events
        pipelineProfile?.end(recordToken)
        let syncToken = pipelineProfile?.begin(.storeSync)
        await syncStore()
        pipelineProfile?.end(syncToken)
        guard isCurrent() else { return }
        benchmarkSession?.observe(available: collected.availability == .available && error == nil && storeError == nil,
                                  cadence: requestedCadence, processCount: collected.processes.count)
        refreshCount += 1
        if panelRenderPath != nil { renderPanelIfRequested() }
        let notificationToken = pipelineProfile?.begin(.notifications)
        await deliverNotifications(recorded, generation: activeGeneration) { [weak self] event in await self?.deliver(event, epoch: observedEpoch) }
        pipelineProfile?.end(notificationToken)
    }
    func deliverNotifications(_ events: [AlertEvent], generation activeGeneration: Int, delivery: (AlertEvent) async -> Void) async {
        for event in events where event.notificationEligible && event.category != .lowActivityServer {
            guard activeGeneration == generation, settings.notificationsEnabled, !sleeping, !locked, !paused else { break }
            guard settings.alertEnabledRules.contains(event.category.rawValue) else { continue }
            if [.appCPU, .appMemoryGrowth].contains(event.category), settings.excludedApplications.contains(event.entityID) { continue }
            await delivery(event)
        }
    }
    func acceptHistory(_ retention: HistoryRetention, updateChecks: Bool = false, launchAtLogin: Bool = false, notifications: Bool = false) async {
        guard !settingsLocked, !quitting else { return }
        settings.retention = retention
        if updatesSupported { settings.updateChecks = updateChecks }
        await saveSettings()
        guard !quitting else { return }
        showOnboarding = false
        await refresh()
        startRequestedBenchmark()
        // Each asks macOS, which may show its own prompt, so they follow the choice that starts monitoring.
        if launchAtLogin { await self.launchAtLogin(true) }
        if notifications { await self.notifications(true) }
    }
    private func startRequestedBenchmark() {
        let args = CommandLine.arguments
        guard isPerformanceVerification, benchmarkTask == nil, !quitting,
              let i = args.firstIndex(of: "--benchmark"), args.indices.contains(i + 1),
              let seconds = Double(args[i + 1]), seconds.isFinite, seconds >= 30,
              let p = args.firstIndex(of: "--benchmark-output"), args.indices.contains(p + 1) else { return }
        let output = URL(fileURLWithPath: args[p + 1])
        let session = GUIBenchmarkSession(seconds: seconds, output: output, retention: settings.retention?.rawValue ?? "unknown", presentationMode: benchmarkPresentationMode, historySeed: verificationSeedEvidence)
        benchmarkSession = session
        let profileOutputInvalid: Bool
        switch AppPipelineProfile.outputChoice(arguments:args,benchmarkOutput:output) {
        case .disabled: profileOutputInvalid = false
        case .configured(let profileOutput):
            pipelineProfile = AppPipelineProfile(output:profileOutput); profileOutputInvalid = false
        case .invalid:
            profileOutputInvalid = true
            FileHandle.standardError.write(Data("Pipeline profile disabled: requires an absolute output path distinct from benchmark report and status.\n".utf8))
        }
        benchmarkTask = Task {
            do {
                try await Task.sleep(for: .seconds(30))
                if args.contains("--benchmark-hidden") { NSApplication.shared.hide(nil) }
                session.begin(active: !paused && !sleeping && !locked && !clearingHistory && error == nil && storeError == nil && store != nil)
                guard session.evidence.phase == .measuring else { session.finish(active: false); return }
                pipelineProfile?.start()
                try await Task.sleep(for: .seconds(seconds))
                session.finish(active: !paused && !sleeping && !locked && !clearingHistory && error == nil && storeError == nil && store != nil)
            } catch { session.invalidate("The benchmark was cancelled before completion."); session.finish(active: false) }
            pipelineProfile?.finish(benchmarkPhase:session.evidence.phase.rawValue)
            if session.writeFailed || pipelineProfile?.writeFailed == true || profileOutputInvalid { self.error = localized("The requested local performance report could not be completed.") }
        }
    }
    func saveSettings() async {
        benchmarkSession?.invalidate("Settings changed during the run.")
        guard !savingSettings else { return }
        savingSettings = true
        defer { savingSettings = false; resumeHeldRelaunch() }
        repeat {
            // Never write a pre-load draft over saved settings; the pending import replaces it. Checked before the store
            // read (which would wait behind a load) and again after it, so nothing suspends between the check and the write.
            guard !settingsLoading, !quitting else { break }
            let previous = await store?.metadata().settings
            guard !settingsLoading, !quitting else { break }
            let revision = settingsRevision
            let requested = settings
            // The engine takes the new exclusions first, so an evaluation that runs meanwhile cannot use the old ones.
            let interrupted = await configureAlerts()
            await store?.updateSettings(requested)
            // Only now: this may save, and before it the store would save what was just excluded.
            await store?.amendAlerts(interrupted)
            // Open alerts History purged for an exclusion change must not be revived by the engine's later observations.
            // Their notifications go too, as do those of alerts a shorter retention removed.
            if let previous, previous.excludedApplications != requested.excludedApplications || previous.excludedProjects != requested.excludedProjects || previous.retention != requested.retention,
               let kept = await store?.metadata().alerts {
                // Nor may anything from while saved history was off be saved once it is on.
                let startsSaving = previous.retention == .off && requested.retention != .off
                if startsSaving || previous.excludedApplications != requested.excludedApplications || previous.excludedProjects != requested.excludedProjects {
                    await alerts.forgetEvents(except: Set(kept.map(\.id)))
                }
                if startsSaving { await alerts.suspendObservation() }
                notificationEpoch += 1
                await withdrawNotifications(except: Set(kept.map(\.id.uuidString)))
            }
            await syncStore()
            if revision == settingsRevision { break }
        } while true
    }
    /// Every saved alert, dismissed ones too: the engine must know them, or the same condition would open and notify again.
    private func restoreAlerts() async {
        guard let store else { return }
        let now = await store.trustedNow()
        await store.amendAlerts(await alerts.restore(events: store.metadata().alerts, now: now.date, steady: now.steady))
        await syncStore()
    }
    /// Nothing is watching the open alerts until sampling goes on, and the Alerts screen says so.
    private func stopWatchingAlerts() async { await store?.amendAlerts(await alerts.suspendObservation()) }
    /// Returns the open alerts nobody watches until the next sample. Where nothing is open yet, there are none to save.
    @discardableResult private func configureAlerts() async -> [AlertEvent] {
        await alerts.updateSettings(AlertSettings(enabledRules: Set(settings.alertEnabledRules.compactMap(AlertCategory.init(rawValue:))), excludedApplications: settings.excludedApplications, excludedProjects: settings.excludedProjects, diskThresholdBytes: settings.diskThresholdBytes,
                                                  lifetime: settings.retention.map { $0 == .off ? 900 : $0.seconds } ?? 900))
    }
    /// `selectionOnly` keeps the store's decoded rows, which stay valid for a new screen, group or range while the window shows
    /// history. Hiding, locking, sleeping, exclusions, retention and Clear drop them.
    private func invalidateHistoryPresentation(selectionOnly: Bool = false) {
        historyPresentationEpoch += 1
        aggregates = []; inspectorHistoryPoints = []; inspectorHistoryEntity = nil
        if !selectionOnly { retainedHistoryNames = ["system": "System"]; recentHistoryNames = ["system": "System"] }
        recentHistoryPoints = []
        historyQueryError = nil; inspectorHistoryError = nil
        historyQueryPending = false; inspectorHistoryPending = false
        guard !selectionOnly else { return }
        let store = store
        Task { await store?.clearQueryCache() }
    }
    private func historySelectionChanged() {
        invalidateHistoryPresentation(selectionOnly: historyPresentationAllowed)
        markHistoryPresentationPending()
        Task { await refreshHistoryPresentation() }
    }
    private func markHistoryPresentationPending() {
        guard store != nil, historyPresentationAllowed, settings.retention != nil else { return }
        if destination == .history { historyQueryPending = true }
        else if selectedInspectorEntity != nil { inspectorHistoryPending = true }
    }
    private func historyPresentationUnavailable() {
        historyQueryPending = false; inspectorHistoryPending = false
        if destination == .history { historyQueryError = localized("History measurements unavailable") }
        else if selectedInspectorEntity != nil { inspectorHistoryError = localized("History measurements unavailable") }
    }
    private var historyPresentationAllowed: Bool {
        fullWindowVisible && !locked && !sleeping && !clearingHistory && !quitting
    }
    private var selectedInspectorEntity: String? {
        guard let selectedGroupID else { return nil }
        switch destination {
        case .applications: return "app:" + selectedGroupID
        default: return nil
        }
    }
    /// Saved settings always replace the pre-load draft; settings writers are refused until then.
    private func importSavedSettings() async {
        if let state = await store?.metadata() { settings = state.settings }
        settingsLoading = false
        resumeHeldRelaunch()
        let migrated = ExclusionMigration.settings(settings)
        if migrated != settings, !quitting { settings = migrated; await saveSettings() }
        await syncStore()
        offerFirstChoice()
    }
    /// Only a store without saved settings has no choice yet. One that can't be read has, and choosing again would delete
    /// history without asking.
    private func offerFirstChoice() { showOnboarding = settings.retention == nil && storeReadable && !quitting }
    private func syncStore() async {
        guard !clearingHistory, !quitting else { return }
        let activeGeneration = generation
        markHistoryPresentationPending()
        guard let state = await store?.metadata() else { return }
        guard activeGeneration == generation, !clearingHistory, !quitting else { return }
        alertEvents = state.alerts.filter { $0.dismissedAt == nil && !dismissedAlertIDs.contains($0.id) }.sorted { $0.updatedAt > $1.updatedAt }
        storageBytes = state.storageBytes; shortenedByCap = state.shortenedByCap; storeError = state.error.map { localized($0) }; storeReadable = state.readable
        guard historyPresentationAllowed else { return }
        // A pending exclusion/retention write must not query the previous store scope.
        guard settings.retention == state.settings.retention,
              settings.excludedApplications == state.settings.excludedApplications,
              settings.excludedProjects == state.settings.excludedProjects else { return }
        let epoch = historyPresentationEpoch, settingsToken = settingsRevision
        if settings.retention == .off {
            if destination == .history {
                let entity = historyEntity
                let names = await store?.recentHistoryEntities() ?? [:]
                let points = await recentHistory(for: entity)
                guard activeGeneration == generation, epoch == historyPresentationEpoch, settingsToken == settingsRevision,
                      historyPresentationAllowed, destination == .history, historyEntity == entity else { return }
                if entity != "system" && names[entity] == nil { historyEntity = "system"; return }
                recentHistoryNames = names; recentHistoryPoints = points; historyQueryPending = false
            }
            if let entity = selectedInspectorEntity { await refreshInspectorHistoryPresentation(for: entity) }
            return
        }
        guard state.readable else { invalidateHistoryPresentation(); historyPresentationUnavailable(); return }
        if destination == .history {
            let entities = await store?.entities() ?? []
            guard activeGeneration == generation, epoch == historyPresentationEpoch, settingsToken == settingsRevision,
                  historyPresentationAllowed, destination == .history else { return }
            retainedHistoryNames = Dictionary(entities.map { ($0.id, $0.name) }, uniquingKeysWith: { _, new in new })
            retainedHistoryNames["system"] = "System"
            await receiveHistoryQuery(entityID: historyEntity, inspector: false, revision: state.revision) { entity, since, until in
                await self.store?.history(entityID: entity, since: since, until: until)
            }
        } else if let entity = selectedInspectorEntity {
            await receiveHistoryQuery(entityID: entity, inspector: true, revision: state.revision) { entity, since, until in
                await self.store?.history(entityID: entity, since: since, until: until)
            }
        }
    }
    // The same acceptance guard protects actor replies and delayed-reply regression tests.
    func receiveHistoryQuery(entityID: String, inspector: Bool, revision: UInt64,
                             fetch: (String, Date, Date) async -> HistoryQuery?) async {
        guard historyPresentationAllowed, settings.retention != nil, settings.retention != .off,
              historyHours.isFinite, historyHours > 0, historyHours <= 720,
              inspector ? selectedInspectorEntity == entityID : (destination == .history && historyEntity == entityID) else { return }
        let activeGeneration = generation, epoch = historyPresentationEpoch, settingsToken = settingsRevision
        let hours = historyHours, selectedDestination = destination
        if inspector { inspectorRequestRevision += 1 } else { historyRequestRevision += 1 }
        let request = inspector ? inspectorRequestRevision : historyRequestRevision
        if inspector { inspectorHistoryPending = true; inspectorHistoryError = nil }
        else { historyQueryPending = true; historyQueryError = nil }
        let until = Date(), since = until.addingTimeInterval(-hours * 3600)
        let query = await fetch(entityID, since, until)
        guard activeGeneration == generation, epoch == historyPresentationEpoch, settingsToken == settingsRevision,
              historyPresentationAllowed, historyHours == hours, destination == selectedDestination,
              request == (inspector ? inspectorRequestRevision : historyRequestRevision),
              inspector ? selectedInspectorEntity == entityID : historyEntity == entityID else { return }
        if inspector { inspectorHistoryPending = false } else { historyQueryPending = false }
        guard let query, query.entityID == entityID, query.since == since, query.until == until,
              query.revision == revision, query.error == nil else {
            if inspector { inspectorHistoryPoints = []; inspectorHistoryEntity = entityID; inspectorHistoryError = localized("History measurements unavailable") }
            else { aggregates = []; historyQueryError = localized("History measurements unavailable") }
            return
        }
        if inspector { inspectorHistoryPoints = query.points; inspectorHistoryEntity = entityID; inspectorHistoryError = nil }
        else { aggregates = query.points; historyQueryError = nil }
    }
    func refreshInspectorHistoryPresentation(for entity: String) async {
        guard historyPresentationAllowed, selectedInspectorEntity == entity else { return }
        if settings.retention != .off { await syncStore(); return }
        let activeGeneration = generation, epoch = historyPresentationEpoch, settingsToken = settingsRevision
        inspectorHistoryPending = true; inspectorHistoryError = nil
        let points = await recentHistory(for: entity)
        guard activeGeneration == generation, epoch == historyPresentationEpoch, settingsToken == settingsRevision,
              historyPresentationAllowed, settings.retention == .off, selectedInspectorEntity == entity else { return }
        inspectorHistoryEntity = entity; inspectorHistoryPoints = points; inspectorHistoryPending = false
    }
    func refreshHistoryPresentation() async { await syncStore() }
    func expireMemoryHistory(now: Date = Date()) async {
        expireOverviewPresentation(now: now)
        let expired = await store?.expireRecent(now: now) == true
        // While paused nothing replaces the last sample; after 15 minutes it is no longer shown, whatever the retention.
        let stale = snapshot.availability == .available && now.timeIntervalSince(snapshot.timestamp) > 900
        if stale {
            // It keeps its time, so turning history Off later still knows how old everything is.
            snapshot = Snapshot(timestamp: snapshot.timestamp, availability: .stale)
            applications = []; projects = []; agents = AgentActivity()
            if !holdsStopResult { selectedProcess = nil; stopTarget = nil }
        }
        // With history Off nothing outlives 15 minutes without a sample, however the last one ended.
        let forgot = settings.retention == .off && now.timeIntervalSince(snapshot.timestamp) > 900 && forgottenSample != snapshot.timestamp
        if forgot {
            readingEpoch += 1; forgottenSample = snapshot.timestamp; forgetWithoutHistory(); await alerts.reset()
        }
        // The store may just have saved what it could not before, so its notice is refreshed.
        guard expired || stale || forgot else { if storeError != nil { await syncStore() }; return }
        if expired {
            memoryHistoryRevision += 1
            // With history Off a notification goes when the alert it is about does.
            if settings.retention == .off, notifier != nil, let kept = await store?.metadata().alerts { await withdrawNotifications(except: Set(kept.map(\.id.uuidString))) }
        }
        await syncStore()
    }
    func recentHistory(for entity: String) async -> [HistoryAggregate] {
        let activeGeneration = generation, settingsToken = settingsRevision
        guard settings.retention == .off, !locked, !sleeping, !clearingHistory, !quitting,
              !(entity.hasPrefix("app:") && settings.excludedApplications.contains(String(entity.dropFirst(4)))),
              !(entity.hasPrefix("project:") && settings.excludedProjects.contains(String(entity.dropFirst(8)))) else { return [] }
        let points = await store?.recentHistory(entityID: entity) ?? []
        guard activeGeneration == generation, settingsToken == settingsRevision, settings.retention == .off, !locked, !sleeping, !clearingHistory, !quitting else { return [] }
        return points
    }
    func togglePause() {
        guard !settingsLocked, !quitting else { return }
        benchmarkSession?.invalidate("Monitoring pause changed during the run.")
        generation += 1
        settings.paused.toggle()
        resuming = !paused; lastRefresh = nil
        if paused { updateOverviewPresentation() }
        Task {
            // First: a reading under way can hold up the sampler, and a review from before must not work meanwhile.
            await actions.resetObservation()
            await sampler.resetBaselines()
            await store?.suspendObservation()
            await stopWatchingAlerts()
            await saveSettings()
            if !paused { await refresh() }
        }
    }
    func setAlias(_ id: String, value: String) {
        guard !settingsLocked else { return }
        let name = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        if name.isEmpty { settings.aliases.removeValue(forKey: id) } else { settings.aliases[id] = name }
        Task { await saveSettings() }
    }
    /// Applies a settings change, or returns it unapplied when it would delete saved history, so the view asks first.
    func changeOrAsk(_ change: @escaping (inout HistorySettings) -> Void) async -> PendingHistoryDeletion? {
        guard !settingsLocked else { return nil }
        var proposed = settings
        change(&proposed)
        let impact = await store?.deletionImpact(of: proposed) ?? HistoryDeletionImpact()
        guard impact.isEmpty else { return PendingHistoryDeletion(impact: impact, change: change) }
        self.change(change)
        return nil
    }
    func change(_ change: (inout HistorySettings) -> Void) {
        guard !settingsLocked, !quitting else { return }
        change(&settings)
        Task { await saveSettings() }
    }
    static func exclusion(_ id: String, projects: Bool, excluded: Bool) -> (inout HistorySettings) -> Void {
        { settings in
            if projects { if excluded { settings.excludedProjects.insert(id) } else { settings.excludedProjects.remove(id) } }
            else { if excluded { settings.excludedApplications.insert(id) } else { settings.excludedApplications.remove(id) } }
        }
    }
    /// Clear was refused because the Keychain is locked, and Settings asks what to do. Nothing was deleted.
    var clearRefused = false
    /// `resettingPreferences` also deletes names, exclusions and every other setting, and starts Amid over.
    func clearHistory(resettingPreferences: Bool = false) async {
        guard !quitting else { return }
        // Asked before anything on screen changes.
        if !resettingPreferences, await store?.refusesClear() == true { clearRefused = true; return }
        benchmarkSession?.invalidate("History was cleared during the run.")
        generation += 1
        clearingHistory = true; clears += 1; resuming = false
        // Starting over hides its controls until the first question is answered.
        if resettingPreferences { keepAwake.stop() }
        notificationEpoch += 1
        notifier?.withdrawAll()
        invalidateHistoryPresentation()
        overviewSourceCleared = true
        overviewPresentation = OverviewPresentation()
        snapshot = .empty
        applications = []; projects = []; agents = AgentActivity(); forgetAgents(); AppIcons.shared.forget()
        recentHistoryPoints = []; recentHistoryNames = ["system": "System"]
        selectedProcess = nil; stopTarget = nil; selectedGroupID = nil
        historyEntity = "system"
        await actions.resetObservation()
        await sampler.resetBaselines(); lastRefresh = nil
        let result = await store?.clear(resettingPreferences: resettingPreferences)
        if result?.refused == true { clearRefused = true }
        // Clear restored saved preferences it could not read before (Keychain locked at launch); the window adopts them.
        let adopted = resettingPreferences ? HistorySettings() : result?.recovered
        if let adopted, adopted != settings { settings = adopted }
        if result?.refused != true { await alerts.reset(); dismissedAlertIDs.removeAll() }
        if adopted != nil { await configureAlerts() }
        clearingHistory = false
        resumeHeldRelaunch()
        await syncStore()
        offerFirstChoice()
    }
    /// Only saving failed: reloading would drop what memory still holds, so this saves again and never loads.
    func saveHistoryNow() async {
        guard !quitting, !clearingHistory else { return }
        await store?.flush(); await syncStore()
    }
    func retryStore() async {
        guard !quitting, !clearingHistory, !settingsLoading else { return }
        settingsLoading = true
        await store?.load()
        await importSavedSettings()
        await configureAlerts()
        await restoreAlerts()
    }
    func dismissAlert(_ event: AlertEvent) {
        dismissedAlertIDs.insert(event.id); alertEvents.removeAll { $0.id == event.id }
        notifier?.withdraw([event.id.uuidString])
        var dismissed = event; dismissed.dismissedAt = Date(); dismissed.notificationEligible = false
        Task { await store?.amendAlerts([await alerts.dismiss(event.id) ?? dismissed]); await syncStore() }
    }
    func previewStop(_ process: ProcessSample) async -> StopPreview {
        let activeGeneration = generation
        await refresh()
        guard activeGeneration == generation, !paused, !sleeping, !locked, !clearingHistory else {
            return .unavailable(process: process, reason: localized("Monitoring is suspended; review after resuming."))
        }
        var preview = await actions.preview(process: snapshot.processes.first { $0.identity == process.identity } ?? process, snapshot: snapshot, projectBoundaries: settings.projectBoundaries,
                                            leftByAgent: leftover(holding: process) != nil)
        guard activeGeneration == generation else { return .unavailable(process: process, reason: localized("Monitoring is suspended; review after resuming.")) }
        preview.observation = activeGeneration
        return preview
    }
    func confirmStop(_ preview: StopPreview, confirmed: Bool, developmentConfirmed: Bool = false) async -> StopResult {
        await finishStop(preview, confirmed: confirmed) {
            await actions.confirm(preview: preview, confirmed: confirmed, developmentConfirmed: developmentConfirmed)
        }
    }
    func finishStop(_ preview: StopPreview, confirmed: Bool, operation: () async -> StopResult) async -> StopResult {
        stopsInFlight += 1
        defer { stopsInFlight -= 1; resumeHeldRelaunch() }
        let activeGeneration = generation
        let activeClears = clears, isOver = preview.observation.map { $0 != generation } ?? false
        guard !isOver, !paused, !sleeping, !locked, !clearingHistory, !quitting else {
            let refused = StopPreview.unavailable(process: preview.process, reason: localized("Monitoring is suspended; review after resuming."))
            return ActionSafety.confirm(preview: refused, current: .empty, confirmed: confirmed)
        }
        let result = await operation()
        guard !paused, !clearingHistory, activeClears == clears else { return result }
        // Quit waits for this. A lock or sleep meanwhile doesn't undo what was done either, unless nothing is saved.
        let undisturbed = activeGeneration == (quitting ? quitFromGeneration : generation) && !sleeping && !locked
        let saves = settings.retention != nil && settings.retention != .off && result.signalsSent > 0
        if confirmed, undisturbed || (saves && !quitting) {
            // The previewed owner is checked against exclusions too: the target may have left every later snapshot.
            await store?.recordAction(ActionRecord(operation: "gracefulStop", result: result.message, targetID: result.targetID),
                                      applicationID: preview.process.applicationID, projectPath: preview.process.projectPath)
            // Its ports may be gone while it still runs, so nothing remembered about it is shown again.
            if undisturbed, !quitting { await refreshNow() }
        }
        return result
    }
    func notifications(_ enabled: Bool) async {
        guard !settingsLocked, !quitting else { return }
        if enabled {
            do {
                guard let notifier else { throw CocoaError(.featureUnsupported) }
                let allowed = try await notifier.requestAuthorization()
                settings.notificationsEnabled = allowed
                await saveSettings()
                if !allowed { error = localized("Notifications were not allowed. In-app alerts remain available.") }
            } catch { self.error = localized("Notification permission is unavailable. In-app alerts remain available.") }
        } else { settings.notificationsEnabled = false; await saveSettings() }
    }
    func launchAtLogin(_ enabled: Bool) async {
        guard !settingsLocked, !quitting else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try await SMAppService.mainApp.unregister() }
            settings.launchAtLogin = enabled; await saveSettings()
        } catch { self.error = localized("Launch at login could not be changed. Review Login Items in System Settings.") }
    }
    /// Both can be changed in System Settings too. Opening at login is what macOS says it is; notifications that are allowed
    /// may still not be wanted, so those are only ever turned off here.
    func matchSystemSettings(opensAtLogin: Bool = SMAppService.mainApp.status == .enabled) async {
        guard !settingsLocked, !quitting else { return }
        let allowed = settings.notificationsEnabled ? await notifier?.isAuthorized() ?? true : true
        guard !settingsLocked, !quitting else { return }
        var matched = settings
        matched.launchAtLogin = opensAtLogin
        if !allowed { matched.notificationsEnabled = false }
        if matched != settings { settings = matched; await saveSettings() }
    }
    /// "Sustained CPU · Xcode": the rule plus the entity it is about, with the user's alias when there is one.
    func alertHeadline(_ event: AlertEvent) -> String {
        switch event.category {
        case .appCPU, .appMemoryGrowth:
            return event.title + " · " + displayName(event.entityID, fallback: event.entityName ?? event.entityID)
        case .diskCapacity, .lowActivityServer:
            return event.entityName.map { event.title + " · " + $0 } ?? event.title
        case .memoryPressure, .swapGrowth:
            return event.title
        }
    }
    /// `epoch` is the notification epoch from before the alert was evaluated, so one purged since then is not shown.
    func deliver(_ event: AlertEvent, epoch: Int? = nil) async {
        let epoch = epoch ?? notificationEpoch, id = event.id.uuidString
        guard let notifier, epoch == notificationEpoch, !dismissedAlertIDs.contains(event.id) else { return }
        do { try await notifier.add(id: id, title: "Amid · " + alertHeadline(event), body: event.detail) }
        catch { self.error = localized("Notification delivery failed. The event remains in Alerts."); return }
        // Dismissed, cleared or purged while it was being delivered.
        if epoch != notificationEpoch || dismissedAlertIDs.contains(event.id) { notifier.withdraw([id]) }
    }
    private func withdrawNotifications(except kept: Set<String>) async {
        guard let notifier else { return }
        let removed = await notifier.delivered().filter { !kept.contains($0) }
        if !removed.isEmpty { notifier.withdraw(removed) }
    }
    func installLifecycleObservers() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // Before this returns, because the Mac may be asleep before a task gets to run.
            MainActor.assumeIsolated { self?.keepAwake.macWillSleep() }
            Task { @MainActor in await self?.setSuspension("sleep", enabled: true) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.macDidWake() } })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.setSuspension("session", enabled: true) } })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.setSuspension("session", enabled: false) } })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.setSuspension("screen", enabled: true) } })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.setSuspension("screen", enabled: false) } })
    }
    /// The screen may have locked on the way to sleep without Amid being told, and then waking up must not start measuring.
    /// The unlock is always told.
    func macDidWake(session: [String: Any]? = CGSessionCopyCurrentDictionary() as? [String: Any]) async {
        if session?["CGSSessionScreenIsLocked"] as? Bool == true, !screenLocked { await setSuspension("screen", enabled: true) }
        await setSuspension("sleep", enabled: false)
    }
    func setSuspension(_ reason: String, enabled: Bool) async {
        if enabled { benchmarkSession?.invalidate("Monitoring suspended: " + reason) }
        if enabled, reason == "sleep" { keepAwake.macWillSleep() }
        generation += 1; lastRefresh = nil
        switch reason {
        case "sleep": sleeping = enabled
        case "screen": screenLocked = enabled
        default: sessionInactive = enabled
        }
        // At once: a quick unlock while the rest waits must not skip any of it.
        if enabled, settings.retention == .off { forgetWithoutHistory() }
        if sleeping || locked {
            invalidateHistoryPresentation(); overviewSourceCleared = true; overviewPresentation = OverviewPresentation(); resuming = false
            snapshot = .empty; snapshot.availability = sleeping ? .sleeping : .unavailable
            applications = []; projects = []; agents = AgentActivity()
            recentHistoryPoints = []; recentHistoryNames = ["system": "System"]
            if settings.retention == .off || !holdsStopResult { selectedProcess = nil }
            selectedGroupID = nil
            historyEntity = "system"
        }
        // One after another, so a lock never clears what the unlock after it has just measured.
        let earlier = suspensionWork, clears = enabled || sleeping || locked, current = generation
        let work = Task { await earlier?.value; await finishSuspension(clears: clears, generation: current) }
        suspensionWork = work
        await work.value
    }
    private func finishSuspension(clears: Bool, generation current: Int) async {
        await actions.resetObservation()
        await sampler.resetBaselines()
        if clears {
            let off = settings.retention == .off
            await store?.clearMemory(records: off); AppIcons.shared.forget()
            if off { await alerts.reset() } else { await stopWatchingAlerts() }
            await syncStore()
        }
        if !sleeping, !locked, current == generation { await refresh() }
    }
    /// Whether a relaunch for an update may quit the app now: never during a Clear, a settings import or save, or a Stop.
    /// Once quit begins, a held relaunch never runs; Sparkle installs the update as Amid exits instead.
    var readyToRelaunchForUpdate: Bool { !quitting && !clearingHistory && !settingsLoading && !savingSettings && stopsInFlight == 0 }
    private func updaterForUse() -> (any UpdateService)? {
        if let updater { return updater }
        guard let made = makeUpdater?() else { return nil }
        made.onStatus = { [weak self] status in self?.updateStatusChanged(status) }
        made.readyToRelaunch = { [weak self] in self?.readyToRelaunchForUpdate ?? true }
        updater = made
        return made
    }
    private func restoredOffer(_ key: String) -> UpdateOffer? {
        guard let saved = updateDefaults.dictionary(forKey: key) as? [String: String], let version = saved["version"],
              let build = saved["build"], saved["channel"] == (releaseChannel ?? ""),
              UpdateOffer(version: version, build: build).isNewer(than: currentBuild) else {
            updateDefaults.removeObject(forKey: key)
            return nil
        }
        return UpdateOffer(version: version, build: build)
    }
    private func remember(_ offer: UpdateOffer?, _ key: String) {
        if let offer { updateDefaults.set(["version": offer.version, "build": offer.build, "channel": releaseChannel ?? ""], forKey: key) }
        else { updateDefaults.removeObject(forKey: key) }
    }
    private func updateStatusChanged(_ status: UpdateStatus) {
        switch status {
        case let .available(version, build):
            updateOffer = UpdateOffer(version: version, build: build); skippedUpdate = nil
        case let .skipped(version, build):
            updateOffer = nil; skippedUpdate = UpdateOffer(version: version, build: build)
        case .upToDate:
            updateOffer = nil
            // Check Now also sees skipped builds, so "up to date" there means none is newer. The weekly check does not.
            if lastCheckUserInitiated { skippedUpdate = nil }
            if let skipped = skippedUpdate {
                remember(nil, Self.offeredUpdateKey)
                updateStatus = .skipped(version: skipped.version, build: skipped.build)
                return
            }
        case .incompatible:
            updateOffer = nil
        case .unavailable, .idle, .checking, .failed: break
        }
        remember(updateOffer, Self.offeredUpdateKey); remember(skippedUpdate, Self.skippedUpdateKey)
        if status == .idle, let offer = updateOffer { updateStatus = .available(version: offer.version, build: offer.build) }
        else { updateStatus = status }
    }
    /// Check Now, or the weekly check once it is due. Reads only the signed update feed.
    func checkForUpdates(now: Date = Date(), userInitiated: Bool = true) {
        guard !quitting, let updater = updaterForUse() else { return }
        updateDefaults.set(now, forKey: Self.lastUpdateAttemptKey)
        lastCheckUserInitiated = userInitiated
        updateStatus = .checking
        updater.probe(userInitiated: userInitiated)
    }
    /// The weekly check: only when chosen, at most once a week across launches, and never while monitoring is paused,
    /// the screen is locked, the Mac sleeps, history is being cleared, settings are loading or the app quits.
    func checkForUpdatesIfDue(now: Date = Date()) {
        guard makeUpdater != nil else { return }
        let last = updateDefaults.object(forKey: Self.lastUpdateAttemptKey) as? Date
        guard UpdateSchedule.isDue(enabled: settings.updateChecks, lastAttempt: last, now: now,
                                   blocked: paused || locked || sleeping || clearingHistory || quitting || settingsLoading) else { return }
        checkForUpdates(now: now, userInitiated: false)
    }
    /// Starts an install session after the person clicked Install; the updater asks again before relaunching.
    func installUpdate() {
        guard !quitting, updateOffer != nil, let updater = updaterForUse() else { return }
        updater.install()
    }
    private func resumeHeldRelaunch() { if readyToRelaunchForUpdate { updater?.resumeIfReady() } }
    /// This copy found another one running. It reads, samples and saves nothing, and quits.
    func standDown() { quitting = true }
    /// Whether the latest settings still are not on disk after one more try. Quitting then would bring back what they deleted.
    func settingsUnsaved(attempts: Int = 50) async -> Bool {
        guard let store, !quitting, !settingsLoading, !clearingHistory, settings.retention != nil else { return false }
        // Another save may be under way, or start while this one looks; at most five seconds.
        for _ in 0..<attempts {
            if savingSettings { try? await Task.sleep(for: .milliseconds(100)); continue }
            let state = await store.metadata()
            if state.settings == settings, !savingSettings { if state.settingsSaved { return false }; break }
            await saveSettings()
        }
        await store.flush()
        // One answer for both: a save may still be running, or have failed since the line above.
        let state = await store.metadata(), unsaved = !state.settingsSaved || state.settings != settings
        await syncStore()
        return unsaved
    }
    func prepareToQuit() async {
        quitting = true
        // Captured before the first suspension: a Retry import or a Clear in progress decides preferences, so a pre-import
        // draft is never committed over the saved ones.
        let finalSettings = settings, importPending = settingsLoading || clearingHistory
        // A save under way may end after the app does, so quitting withdraws the notifications of purged alerts itself.
        var purging = savingSettings
        invalidateHistoryPresentation()
        overviewSourceCleared = true
        overviewPresentation = OverviewPresentation()
        benchmarkSession?.invalidate("The application quit before benchmark completion.")
        benchmarkSession?.finish(active: false)
        if let phase = benchmarkSession?.evidence.phase { pipelineProfile?.finish(benchmarkPhase:phase.rawValue) }
        keepAwake.stop()
        quitFromGeneration = generation
        generation += 1; loop?.cancel(); lateWatch?.cancel(); benchmarkTask?.cancel()
        selectedProcess = nil; stopTarget = nil; selectedGroupID = nil
        historyEntity = "system"
        // A confirmed Clear or Stop already under way finishes first: the Clear must reach the store before the final
        // flush, and a Stop records its audit entry. At most 15 seconds; a Stop's own verification ends after 10.
        for _ in 0..<150 where stopsInFlight > 0 || clearingHistory { try? await Task.sleep(for: .milliseconds(100)) }
        await actions.resetObservation()
        // A preference change whose save had not reached the store yet is committed with the final flush; later saves stop.
        if !importPending, !settingsLoading, let saved = await store?.metadata().settings, saved != finalSettings { await store?.updateSettings(finalSettings); purging = true }
        if purging, let state = await store?.metadata(), state.readable { await withdrawNotifications(except: Set(state.alerts.map(\.id.uuidString))) }
        // With history Off nothing outlives this run, and a notification may name an app.
        if finalSettings.retention == .off { notificationEpoch += 1; notifier?.withdrawAll() }
        await store?.flush(); await store?.clearMemory(); await alerts.reset()
    }
    var diagnosticPreview: String {
        Diagnostics.preview(snapshot: snapshot, settings: settings, storageBytes: storageBytes, alerts: alertEvents)
    }
    func exportDiagnostics(_ preview: String) {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Amid-diagnostics.json"; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try preview.write(to: url, atomically: true, encoding: .utf8) }
        catch { self.error = localized("Diagnostics could not be saved at the selected location.") }
    }
}

/// Only this app's packaged, known server is enrolled. No user executable allowlist.
private func bundledFixtureAdapters() -> [TrustedServerAdapter] {
    guard let root = Bundle.main.resourceURL?.appendingPathComponent("DevelopmentFixture"),
          let sha = try? String(contentsOf: root.appendingPathComponent("sha256.txt"), encoding: .utf8),
          let cdhash = try? String(contentsOf: root.appendingPathComponent("cdhash.txt"), encoding: .utf8) else { return [] }
    return [TrustedServerAdapter(ownedFixtureExecutable: root.appendingPathComponent("AmidFixture").path, projectRoot: root.path,
                                 expectedSHA256: sha.trimmingCharacters(in: .whitespacesAndNewlines),
                                 expectedCodeDirectoryHash: cdhash.trimmingCharacters(in: .whitespacesAndNewlines))]
}

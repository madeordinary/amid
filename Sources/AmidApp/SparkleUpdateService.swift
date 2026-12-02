import AppKit
import Sparkle
import AmidCore

/// Sparkle-backed updates. Amid decides when to look (Check Now, or the weekly check the person chose); Sparkle's own
/// scheduler and background downloads stay off. An install starts only after a click; Sparkle verifies the archive's
/// signature before extracting it and asks before restarting Amid.
@MainActor
final class SparkleUpdateService: NSObject, UpdateService, SPUUpdaterDelegate {
    var onStatus: ((UpdateStatus) -> Void)?
    var readyToRelaunch: (() -> Bool)?
    private let channels: Set<String>
    private let feed: String?
    private var last: UpdateStatus = .idle
    private var found: UpdateStatus?
    private var weeklyProbe = false
    private var heldRelaunch: (() -> Void)?
    private var started = false
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)

    /// Whether this bundle carries Amid's update feed and public key. `swift run` and test hosts do not.
    static func isConfigured(_ bundle: Bundle = .main) -> Bool {
        ["SUFeedURL", "SUPublicEDKey"].allSatisfy { !((bundle.object(forInfoDictionaryKey: $0) as? String) ?? "").isEmpty }
    }

    init(bundle: Bundle = .main, arguments: [String] = CommandLine.arguments) {
        channels = UpdateChannel.allowed(releaseChannel: bundle.object(forInfoDictionaryKey: "AmidReleaseChannel") as? String)
        // The bundled feed always wins over a URL saved in user defaults. The only override is a loopback feed named at
        // launch, for local end-to-end tests; it still has to carry Amid's signature.
        feed = Self.loopbackFeed(arguments) ?? bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        super.init()
    }

    static func loopbackFeed(_ arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "--update-feed"), arguments.indices.contains(index + 1),
              let url = URL(string: arguments[index + 1]), url.scheme == "http", url.host == "127.0.0.1" else { return nil }
        return url.absoluteString
    }

    func probe(userInitiated: Bool) {
        guard let updater = startedUpdater() else { return emit(.failed) }
        // A probe during an install session would do nothing; keep showing what is known.
        guard !updater.sessionInProgress else { return emit(last) }
        // Sparkle's probe hides skipped builds. A check the person started shows them again, as Sparkle's own does.
        if userInitiated {
            for key in ["SUSkippedVersion", "SUSkippedMajorVersion", "SUSkippedMajorSubreleaseVersion"] { UserDefaults.standard.removeObject(forKey: key) }
        }
        found = nil
        weeklyProbe = !userInitiated
        updater.checkForUpdateInformation()
    }

    func install() {
        guard startedUpdater() != nil else { return emit(.failed) }
        found = nil
        weeklyProbe = false
        NSApplication.shared.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    func resumeIfReady() {
        guard let install = heldRelaunch, readyToRelaunch?() ?? true else { return }
        heldRelaunch = nil
        install()
    }

    private func startedUpdater() -> SPUUpdater? {
        let updater = controller.updater
        if started { return updater }
        // Sparkle's user defaults can override Info.plist, so the scheduler, silent installs, system profiling and any
        // saved feed URL are switched off here too.
        updater.automaticallyChecksForUpdates = false
        updater.automaticallyDownloadsUpdates = false
        updater.sendsSystemProfile = false
        updater.clearFeedURLFromUserDefaults()
        do { try updater.start() } catch { return nil }
        started = true
        return updater
    }

    private func emit(_ status: UpdateStatus) {
        last = status
        onStatus?(status)
    }

    // MARK: SPUUpdaterDelegate

    func allowedChannels(for updater: SPUUpdater) -> Set<String> { channels }

    func feedURLString(for updater: SPUUpdater) -> String? { feed }

    /// Notes are inline plain text in the signed feed; Sparkle never fetches a notes page.
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool { false }

    /// Refuses Sparkle's scheduled background checks outright; only Amid's own calls reach the network.
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if updateCheck == .updatesInBackground {
            throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue),
                          userInfo: [NSLocalizedDescriptionKey: "Amid schedules its own update checks."])
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        found = .available(version: item.displayVersionString, build: item.versionString)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let reason = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber).flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        switch reason {
        case .systemIsTooOld, .systemIsTooNew, .hardwareDoesNotSupportARM64: found = .incompatible
        default: found = .upToDate
        }
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
                 state: SPUUserUpdateState) {
        if choice == .skip { found = .skipped(version: updateItem.displayVersionString, build: updateItem.versionString) }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        // Background checks are refused above; their refusal must not overwrite what the person sees.
        guard updateCheck != .updatesInBackground else { return }
        guard let error = error as NSError? else { return emit(found ?? last) }
        if found == .incompatible { return emit(.incompatible) }
        if error.domain == SUSparkleErrorDomain, error.code == Int(SUError.noUpdateError.rawValue) {
            // The weekly check cannot see a skipped build, so it leaves "Skipped" in place.
            if weeklyProbe, case .skipped = last { return emit(last) }
            return emit(.upToDate)
        }
        if error.domain == SUSparkleErrorDomain, error.code == Int(SUError.installationCanceledError.rawValue) { return emit(last) }
        emit(.failed)
    }

    /// Holds a relaunch while a Clear, a settings import or save, or a Stop is in progress; `resumeIfReady()` runs it once.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard !(readyToRelaunch?() ?? true) else { return false }
        heldRelaunch = installHandler
        return true
    }
}

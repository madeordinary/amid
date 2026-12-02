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
    private var last: UpdateStatus = .idle
    private var found: UpdateStatus?
    private var heldRelaunch: (() -> Void)?
    private var started = false
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)

    /// Whether this bundle carries Amid's update feed and public key. `swift run` and test hosts do not.
    static func isConfigured(_ bundle: Bundle = .main) -> Bool {
        ["SUFeedURL", "SUPublicEDKey"].allSatisfy { !((bundle.object(forInfoDictionaryKey: $0) as? String) ?? "").isEmpty }
    }

    init(bundle: Bundle = .main) {
        channels = UpdateChannel.allowed(releaseChannel: bundle.object(forInfoDictionaryKey: "AmidReleaseChannel") as? String)
        super.init()
    }

    func probe() {
        guard let updater = startedUpdater() else { return emit(.failed) }
        // A probe during an install session would do nothing; keep showing what is known.
        guard !updater.sessionInProgress else { return emit(last) }
        found = nil
        updater.checkForUpdateInformation()
    }

    func install() {
        guard startedUpdater() != nil else { return emit(.failed) }
        found = nil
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
        // Sparkle's user defaults can override Info.plist, so the scheduler and silent installs are switched off here too.
        updater.automaticallyChecksForUpdates = false
        updater.automaticallyDownloadsUpdates = false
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

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) { found = .upToDate }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard let error = error as NSError? else { return emit(found ?? last) }
        if error.domain == SUSparkleErrorDomain, error.code == Int(SUError.noUpdateError.rawValue) { return emit(.upToDate) }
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

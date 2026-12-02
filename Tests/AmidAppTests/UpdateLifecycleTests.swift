import XCTest
@testable import AmidApp
@testable import AmidCore

/// The app's side of updates, with a stand-in updater: who may create it, when the weekly check runs, and when a relaunch
/// for an update may quit the app.
final class UpdateLifecycleTests: XCTestCase {
    @MainActor
    private final class FakeUpdater: UpdateService {
        var probes = 0, installs = 0, resumes = 0
        var userInitiated: [Bool] = []
        var onStatus: ((UpdateStatus) -> Void)?
        var readyToRelaunch: (() -> Bool)?
        func probe(userInitiated: Bool) { probes += 1; self.userInitiated.append(userInitiated) }
        func install() { installs += 1 }
        func resumeIfReady() { if readyToRelaunch?() ?? true { resumes += 1 } }
    }
    @MainActor private final class Count { var value = 0 }
    @MainActor private final class Gate { var continuation: CheckedContinuation<Void, Never>? }
    private func defaults() -> UserDefaults {
        let name = "amid-owned-update-tests-" + UUID().uuidString
        let suite = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return suite
    }

    @MainActor
    func testVerificationLaunchesAndBuildsWithoutAnUpdaterNeverCreateOne() {
        let created = Count()
        let factory: @MainActor () -> (any UpdateService)? = { created.value += 1; return FakeUpdater() }
        for arguments in [["Amid", "--verification"], ["Amid", "--performance-verification"]] {
            let model = AppModel(arguments: arguments, updateService: factory, updateDefaults: defaults())
            XCTAssertFalse(model.updatesSupported); XCTAssertEqual(model.updateStatus, .unavailable)
            model.settings.updateChecks = true
            model.checkForUpdatesIfDue(); model.checkForUpdates()
        }
        let plain = AppModel(arguments: ["Amid"], updateDefaults: defaults())
        XCTAssertFalse(plain.updatesSupported); XCTAssertEqual(plain.updateStatus, .unavailable)
        XCTAssertEqual(created.value, 0, "No updater exists for verification launches.")
    }

    @MainActor
    func testTheWeeklyCheckRunsOnlyWhenChosenAndAtMostWeeklyAcrossLaunches() {
        let fake = FakeUpdater(), store = defaults(), start = Date(timeIntervalSince1970: 1_800_000_000)
        let created = Count()
        let factory: @MainActor () -> (any UpdateService)? = { created.value += 1; return fake }
        let model = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store)
        XCTAssertTrue(model.updatesSupported); XCTAssertEqual(model.updateStatus, .idle)
        model.checkForUpdatesIfDue(now: start)
        XCTAssertEqual(fake.probes, 0); XCTAssertEqual(created.value, 0, "Off by default: no updater is even created.")
        model.settings.updateChecks = true
        model.checkForUpdatesIfDue(now: start)
        XCTAssertEqual(fake.probes, 1); XCTAssertEqual(model.updateStatus, .checking)
        model.checkForUpdatesIfDue(now: start.addingTimeInterval(86_400))
        XCTAssertEqual(fake.probes, 1, "At most once a week.")
        // A later launch reads the last attempt from the same defaults.
        let relaunched = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store)
        relaunched.settings.updateChecks = true
        relaunched.checkForUpdatesIfDue(now: start.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(fake.probes, 1)
        relaunched.settings.paused = true
        relaunched.checkForUpdatesIfDue(now: start.addingTimeInterval(8 * 86_400))
        XCTAssertEqual(fake.probes, 1, "Never while monitoring is paused.")
        relaunched.settings.paused = false
        relaunched.checkForUpdatesIfDue(now: start.addingTimeInterval(8 * 86_400))
        XCTAssertEqual(fake.probes, 2)
    }

    @MainActor
    func testInstallStartsOnlyForAFoundUpdateAndStatusFollowsTheUpdater() {
        let fake = FakeUpdater()
        let model = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: defaults())
        model.installUpdate()
        XCTAssertEqual(fake.installs, 0, "Nothing to install before a check finds an update.")
        model.checkForUpdates()
        fake.onStatus?(.available(version: "0.1.0", build: "4"))
        XCTAssertEqual(model.updateStatus, .available(version: "0.1.0", build: "4"))
        model.installUpdate()
        XCTAssertEqual(fake.installs, 1)
        fake.onStatus?(.failed)
        XCTAssertEqual(model.updateStatus, .failed)
    }

    @MainActor
    func testARelaunchWaitsForAStopInProgressAndResumesOnceItEnds() async {
        let fake = FakeUpdater()
        let model = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: defaults())
        model.checkForUpdates()
        XCTAssertTrue(model.readyToRelaunchForUpdate)
        let preview = StopPreview.unavailable(process: ProcessSample(identity: .init(bootID: "owned-update", pid: 1, uid: 501, startSeconds: 1, startMicroseconds: 0),
                                                                     executable: "/owned/fixture", name: "fixture", applicationID: "owned.fixture",
                                                                     applicationName: "Owned", groupingReason: "fixture"), reason: "fixture")
        var readyDuringStop: Bool?
        _ = await model.finishStop(preview, confirmed: false) {
            readyDuringStop = model.readyToRelaunchForUpdate
            return ActionSafety.confirm(preview: preview, current: .empty, confirmed: false)
        }
        XCTAssertEqual(readyDuringStop, false, "No relaunch while a Stop is being confirmed.")
        XCTAssertTrue(model.readyToRelaunchForUpdate)
        XCTAssertEqual(fake.resumes, 1, "A held relaunch resumes once the Stop ends.")
    }

    @MainActor
    func testTheWeeklyCheckRespectsSkipsAndCheckNowDoesNot() {
        let fake = FakeUpdater(), store = defaults()
        let model = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store)
        model.settings.updateChecks = true
        model.checkForUpdatesIfDue(now: Date(timeIntervalSince1970: 1_800_000_000))
        model.checkForUpdates()
        XCTAssertEqual(fake.userInitiated, [false, true])
    }

    @MainActor
    func testAFoundUpdateStaysOfferedAcrossLaunchesUntilInstalledOrSkipped() {
        let fake = FakeUpdater(), store = defaults(), created = Count()
        let factory: @MainActor () -> (any UpdateService)? = { created.value += 1; return fake }
        let first = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store, currentBuild: "3")
        first.checkForUpdates()
        fake.onStatus?(.available(version: "0.1.0", build: "4"))
        created.value = 0
        let relaunched = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store, currentBuild: "3")
        XCTAssertEqual(relaunched.updateStatus, .available(version: "0.1.0", build: "4"), "Offered again without a new check.")
        XCTAssertEqual(created.value, 0, "Restoring the offer creates no updater and makes no request.")
        relaunched.installUpdate()
        XCTAssertEqual(created.value, 1); XCTAssertEqual(fake.installs, 1)
        let updated = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store, currentBuild: "4")
        XCTAssertEqual(updated.updateStatus, .idle, "Once that build runs, it is no longer offered.")
        XCTAssertNil(store.object(forKey: AppModel.offeredUpdateKey))
        let again = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store, currentBuild: "3")
        again.checkForUpdates()
        fake.onStatus?(.available(version: "0.1.0", build: "4"))
        fake.onStatus?(.skipped(version: "0.1.0", build: "4"))
        let afterSkip = AppModel(arguments: ["Amid"], updateService: factory, updateDefaults: store, currentBuild: "3")
        XCTAssertEqual(afterSkip.updateStatus, .skipped(version: "0.1.0", build: "4"), "A skipped build is not offered again after a restart.")
        XCTAssertNil(afterSkip.updateOffer)
        let verification = AppModel(arguments: ["Amid", "--verification"], updateService: factory, updateDefaults: store, currentBuild: "3")
        XCTAssertEqual(verification.updateStatus, .unavailable)
    }

    @MainActor
    func testNoHeldRelaunchRunsOnceQuitBegins() async {
        let fake = FakeUpdater()
        let model = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: defaults())
        model.checkForUpdates()
        XCTAssertTrue(model.readyToRelaunchForUpdate)
        await model.prepareToQuit()
        XCTAssertFalse(model.readyToRelaunchForUpdate, "Quit owns termination; the update installs as Amid exits.")
    }

    @MainActor
    func testQuitWaitsForAConfirmedStopAndKeepsItsRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-update-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = EphemeralHistoryKeyProvider()
        let store = HistoryStore(directory: directory, keyProvider: provider)
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"], updateDefaults: defaults())
        await model.retryStore()
        let preview = StopPreview.unavailable(process: ProcessSample(identity: .init(bootID: "owned-update", pid: 1, uid: 501, startSeconds: 1, startMicroseconds: 0),
                                                                     executable: "/owned/fixture", name: "fixture", applicationID: "owned.fixture",
                                                                     applicationName: "Owned", groupingReason: "fixture"), reason: "fixture")
        let gate = Gate()
        let stop = Task { @MainActor in
            await model.finishStop(preview, confirmed: true) {
                await withCheckedContinuation { gate.continuation = $0 }
                return ActionSafety.confirm(preview: preview, current: .empty, confirmed: true)
            }
        }
        while gate.continuation == nil { await Task.yield() }
        // Quit begins while the Stop waits for its target to exit, then the Stop finishes.
        let quit = Task { @MainActor in await model.prepareToQuit() }
        try await Task.sleep(for: .milliseconds(300))
        gate.continuation?.resume()
        _ = await stop.value
        await quit.value
        let reloaded = HistoryStore(directory: directory, keyProvider: provider); await reloaded.load()
        let actions = await reloaded.metadata().actions
        XCTAssertEqual(actions.map(\.operation), ["gracefulStop"], "The Stop's audit record survives a quit during its verification.")
    }

    @MainActor
    func testAFailedOrCancelledOperationNeverHidesAFoundUpdate() {
        let fake = FakeUpdater(), store = defaults()
        let first = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "3")
        first.checkForUpdates()
        fake.onStatus?(.available(version: "0.1.0", build: "4"))
        let model = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "3")
        model.installUpdate()
        fake.onStatus?(.idle)
        XCTAssertEqual(model.updateStatus, .available(version: "0.1.0", build: "4"), "Cancelling the install window keeps the offer.")
        fake.onStatus?(.failed)
        XCTAssertEqual(model.updateStatus, .failed)
        XCTAssertEqual(model.updateOffer, UpdateOffer(version: "0.1.0", build: "4"), "An offline check keeps the install button.")
        model.installUpdate()
        XCTAssertEqual(fake.installs, 2)
    }

    @MainActor
    func testTheWeeklyCheckReportsASkippedBuildAsSkippedAndCheckNowClearsIt() {
        let fake = FakeUpdater(), store = defaults(), start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "3")
        first.checkForUpdates()
        fake.onStatus?(.available(version: "0.1.0", build: "4"))
        fake.onStatus?(.skipped(version: "0.1.0", build: "4"))
        let model = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "3")
        model.settings.updateChecks = true
        model.checkForUpdatesIfDue(now: start.addingTimeInterval(8 * 86_400))
        fake.onStatus?(.upToDate)
        XCTAssertEqual(model.updateStatus, .skipped(version: "0.1.0", build: "4"), "Sparkle hides the skipped build from the weekly check.")
        model.checkForUpdates()
        fake.onStatus?(.upToDate)
        XCTAssertEqual(model.updateStatus, .upToDate, "Check Now sees skipped builds, so up to date means none is newer.")
        XCTAssertEqual(AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "3").updateStatus, .idle)
    }

    @MainActor
    func testAnOfferFoundOnAnotherChannelIsNotRestored() {
        let fake = FakeUpdater(), store = defaults()
        let preview = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "5", releaseChannel: "preview")
        preview.checkForUpdates()
        fake.onStatus?(.available(version: "0.2.0", build: "6"))
        let stable = AppModel(arguments: ["Amid"], updateService: { fake }, updateDefaults: store, currentBuild: "5", releaseChannel: nil)
        XCTAssertNil(stable.updateOffer, "A stable build's feed may not offer a preview build.")
        XCTAssertEqual(stable.updateStatus, .idle)
    }

    @MainActor
    func testQuitWaitsForAClearInProgressAndNothingStartsAfterIt() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-update-clear-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"], updateDefaults: defaults())
        await model.retryStore()
        let clear = Task { @MainActor in await model.clearHistory() }
        while !model.clearingHistory { await Task.yield() }
        await model.prepareToQuit()
        // In tests the Clear usually reaches the store before quit's flush anyway; the interleaving cannot be forced
        // here, so this checks the result (quit returns after the Clear) rather than reproducing the race.
        XCTAssertFalse(model.clearingHistory, "Quit replies only after the Clear has reached the store.")
        await clear.value
        let paused = model.settings.paused
        model.togglePause()
        XCTAssertEqual(model.settings.paused, paused, "Pause does not change once quit begins.")
    }
}

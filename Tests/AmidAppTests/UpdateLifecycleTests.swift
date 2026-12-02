import XCTest
@testable import AmidApp
@testable import AmidCore

/// The app's side of updates, with a stand-in updater: who may create it, when the weekly check runs, and when a relaunch
/// for an update may quit the app.
final class UpdateLifecycleTests: XCTestCase {
    @MainActor
    private final class FakeUpdater: UpdateService {
        var probes = 0, installs = 0, resumes = 0
        var onStatus: ((UpdateStatus) -> Void)?
        var readyToRelaunch: (() -> Bool)?
        func probe() { probes += 1 }
        func install() { installs += 1 }
        func resumeIfReady() { if readyToRelaunch?() ?? true { resumes += 1 } }
    }
    @MainActor private final class Count { var value = 0 }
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
}

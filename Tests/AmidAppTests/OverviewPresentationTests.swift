import XCTest
import Observation
import Foundation
@testable import AmidCore
@testable import AmidApp

private final class OverviewChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var countStorage = 0
    func changed() { lock.withLock { countStorage += 1 } }
    var count: Int { lock.withLock { countStorage } }
}

final class OverviewPresentationTests: XCTestCase {
    @MainActor
    func testHiddenPublicationDoesNotInvalidatePresentationAndShowResyncs() {
        let model = AppModel()
        model.settings.retention = .off
        model.snapshot = Snapshot(timestamp: Date(), availability: .available)
        model.snapshot.system.cpuPercent = 10
        model.fullWindowVisible = true
        XCTAssertEqual(model.overviewPresentation.system.cpuPercent, 10)
        model.fullWindowVisible = false
        let changes = OverviewChanges()
        withObservationTracking { _ = model.overviewPresentation.system.cpuPercent; _ = model.overviewStatusTitle } onChange: { changes.changed() }
        model.snapshot.system.cpuPercent = 80
        model.updateOverviewPresentation()
        XCTAssertEqual(changes.count, 0)
        XCTAssertEqual(model.overviewPresentation.system.cpuPercent, 10)
        model.fullWindowVisible = true
        XCTAssertEqual(model.overviewPresentation.system.cpuPercent, 80)
        model.snapshot.system.cpuPercent = 90
        model.updateOverviewPresentation()
        XCTAssertEqual(model.overviewPresentation.system.cpuPercent, 90)
    }
    @MainActor
    func testAcceptedRefreshPublishesVisiblePresentationAtomically() async {
        let model = AppModel()
        model.settings.retention = .off
        model.fullWindowVisible = true
        await model.refresh()
        XCTAssertTrue(model.overviewPresentation.timestamp == model.snapshot.timestamp)
        XCTAssertEqual(model.overviewPresentation.availability, model.snapshot.availability)
        XCTAssertTrue(model.overviewPresentation.applications.map(\.id) == Array(model.applications.prefix(6)).map(\.id))
        XCTAssertTrue(model.overviewPresentation.projects.map(\.id) == Array(model.projects.prefix(4)).map(\.id))
    }
    @MainActor
    func testExpiryWithoutStoreUnderEveryRetentionAndShowDoesNotResurrect() async {
        for retention in [HistoryRetention.off, .day, .week, .month] {
            let model = AppModel()
            model.settings.retention = retention
            let timestamp = Date().addingTimeInterval(-899)
            model.snapshot = Snapshot(timestamp: timestamp, availability: .available)
            model.snapshot.system.cpuPercent = 42
            model.fullWindowVisible = true
            XCTAssertEqual(model.overviewPresentation.system.cpuPercent, 42)
            model.fullWindowVisible = false
            await model.expireMemoryHistory(now: timestamp.addingTimeInterval(901))
            XCTAssertNil(model.overviewPresentation.timestamp)
            XCTAssertNil(model.overviewPresentation.system.cpuPercent)
            model.snapshot.timestamp = Date().addingTimeInterval(-901)
            model.fullWindowVisible = true
            XCTAssertNil(model.overviewPresentation.timestamp)
        }
    }
    @MainActor
    func testClearAndQuitErasePresentation() async {
        let model = AppModel()
        model.snapshot = Snapshot(timestamp: Date(), availability: .available)
        model.snapshot.system.cpuPercent = 12
        model.fullWindowVisible = true
        await model.clearHistory()
        XCTAssertNil(model.overviewPresentation.timestamp)
        XCTAssertTrue(model.overviewPresentation.applications.isEmpty)
        model.fullWindowVisible = false
        model.fullWindowVisible = true
        XCTAssertNil(model.overviewPresentation.timestamp)
        let quitting = AppModel()
        quitting.snapshot = Snapshot(timestamp: Date(), availability: .available)
        quitting.fullWindowVisible = true
        XCTAssertNotNil(quitting.overviewPresentation.timestamp)
        await quitting.prepareToQuit()
        XCTAssertNil(quitting.overviewPresentation.timestamp)
        quitting.fullWindowVisible = false
        quitting.fullWindowVisible = true
        XCTAssertNil(quitting.overviewPresentation.timestamp)
    }
    @MainActor
    func testLockAndSleepClearBeforeShowingAgain() async {
        for reason in ["screen", "sleep"] {
            let model = AppModel()
            model.settings.retention = .week
            model.snapshot = Snapshot(timestamp: Date(), availability: .available)
            model.snapshot.system.cpuPercent = 99
            model.fullWindowVisible = true
            await model.setSuspension(reason, enabled: true)
            XCTAssertNil(model.overviewPresentation.timestamp)
            model.fullWindowVisible = false
            model.fullWindowVisible = true
            XCTAssertNil(model.overviewPresentation.timestamp)
        }
    }
    func testRowsAreBoundedDisplayValuesWithExactIdentityAndUnknowns() {
        let identity = ProcessIdentity(bootID: "synthetic", pid: 1, uid: 501, startSeconds: 1, startMicroseconds: 0)
        var process = ProcessSample(identity: identity, parentPID: 0, executable: "/synthetic/node", name: "node", cpuPercent: nil, memoryBytes: 123, memoryMethod: .rss, applicationID: "app", applicationName: "App", groupingReason: "test")
        process.endpoints = [Endpoint(address: "127.0.0.1", port: 9000, family: "IPv4", scope: "loopback"), Endpoint(address: "127.0.0.1", port: 1000, family: "IPv4", scope: "loopback")]
        let groups = (0..<9).map { ResourceGroup(id: "id-\($0)", name: "Name-\($0)", processes: [process]) }
        var snapshot = Snapshot(timestamp: Date(), availability: .available)
        snapshot.system.memory.active = nil
        let value = OverviewPresentation(snapshot: snapshot, applications: groups, projects: groups)
        XCTAssertEqual(value.applications.count, 6)
        XCTAssertEqual(value.projects.count, 4)
        XCTAssertEqual(value.applications.first?.id, "id-0")
        XCTAssertEqual(value.applications.first?.processCount, 1)
        XCTAssertEqual(value.applications.first?.memoryBytes, 123)
        XCTAssertEqual(value.applications.first?.memoryMethod, .rss)
        XCTAssertNil(value.applications.first?.cpuPercent)
        XCTAssertEqual(value.projects.first?.ports, "1000, 9000")
        XCTAssertNil(value.system.memory.active)
    }
    /// B8: dual-stack listeners on one port count once and ports sort numerically, not as text.
    func testProjectPortsAreDistinctAndNumericallySorted() {
        func process(_ pid: Int32, _ endpoints: [Endpoint], cpu: Double) -> ProcessSample {
            ProcessSample(identity: .init(bootID: "b", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/node", name: "node",
                          cpuPercent: cpu, memoryBytes: 10, memoryMethod: .footprint, projectPath: "/work/site", applicationID: "executable:/node",
                          applicationName: "node", groupingReason: "test", endpoints: endpoints, portAvailability: .available)
        }
        let snapshot = Snapshot(timestamp: Date(), processes: [
            process(1, [.init(address: "127.0.0.1", port: 10000, family: "IPv4", scope: "Loopback")], cpu: 5),
            process(2, [.init(address: "127.0.0.1", port: 3000, family: "IPv4", scope: "Loopback"),
                        .init(address: "::1", port: 3000, family: "IPv6", scope: "Loopback")], cpu: 50)
        ], availability: .available)
        let presentation = OverviewPresentation(snapshot: snapshot, applications: ResourceGroup.applications(snapshot), projects: ResourceGroup.projects(snapshot))
        XCTAssertEqual(presentation.projects.first?.ports, "3000, 10000")
        XCTAssertEqual(presentation.listenerCount, 2, "Listeners count per process and port, as the Ports screen shows them")
    }
    /// The busiest list ranks every group by CPU, independent of the memory ordering.
    func testBusiestRanksAllGroupsByCPU() {
        func process(_ pid: Int32, app: String, cpu: Double?, memory: UInt64) -> ProcessSample {
            ProcessSample(identity: .init(bootID: "b", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/\(app)", name: app,
                          cpuPercent: cpu, memoryBytes: memory, memoryMethod: .footprint, applicationID: app, applicationName: app, groupingReason: "test")
        }
        var processes = (0..<10).map { process(Int32($0 + 10), app: "big\($0)", cpu: 1, memory: 1_000_000_000) }
        processes.append(process(2, app: "busy", cpu: 400, memory: 1_000))
        processes.append(process(3, app: "unknown", cpu: nil, memory: 2_000_000_000))
        let snapshot = Snapshot(timestamp: Date(), processes: processes, availability: .available)
        let presentation = OverviewPresentation(snapshot: snapshot, applications: ResourceGroup.applications(snapshot), projects: [])
        XCTAssertEqual(presentation.busiest.first?.id, "busy")
        XCTAssertFalse(presentation.busiest.contains { $0.id == "unknown" }, "No CPU reading is not zero CPU")
        XCTAssertFalse(presentation.applications.contains { $0.id == "busy" }, "Largest is by memory")
    }
    /// CPU no readable process accounts for is shown only when material, and never negative.
    func testUnattributedCPUIsAnEstimateShownOnlyWhenMaterial() {
        func snapshot(system: Double, processCPU: [Double]) -> OverviewPresentation {
            var snapshot = Snapshot(timestamp: Date(), processes: processCPU.enumerated().map { index, cpu in
                ProcessSample(identity: .init(bootID: "b", pid: Int32(index + 1), uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/a\(index)", name: "a",
                              cpuPercent: cpu, applicationID: "a\(index)", applicationName: "a", groupingReason: "test")
            }, availability: .available)
            snapshot.system.logicalCPUCount = 8; snapshot.system.cpuPercent = system
            return OverviewPresentation(snapshot: snapshot, applications: ResourceGroup.applications(snapshot), projects: [])
        }
        let gap = snapshot(system: 50, processCPU: [80, 80])  // 160% of one core = 20% of 8 cores
        XCTAssertEqual(gap.attributedCPU ?? -1, 20, accuracy: 0.0001)
        XCTAssertEqual(gap.unattributedCPU ?? -1, 30, accuracy: 0.0001)
        XCTAssertNil(snapshot(system: 22, processCPU: [80, 80]).unattributedCPU, "A gap under 5 points is noise")
        XCTAssertNil(snapshot(system: 10, processCPU: [80, 80]).unattributedCPU, "Asynchronous counters can overshoot; never negative")
    }
}

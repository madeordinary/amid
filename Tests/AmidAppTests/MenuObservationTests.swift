import XCTest
import Observation
import Foundation
import AmidCore
@testable import AmidApp

private final class ChangeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func changed() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

final class MenuObservationTests: XCTestCase {
    @MainActor
    func testUnchangedStoreStateDoesNotNotifyWindowObserversButChangesDo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-store-observation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        let model = AppModel(store: store)
        model.settings.retention = .week
        await model.saveSettings()
        await model.refreshHistoryPresentation()
        let unchanged = ChangeCount()
        withObservationTracking { _ = model.error; _ = model.storeError; _ = model.alertEvents; _ = model.storageBytes; _ = model.shortenedByCap } onChange: { unchanged.changed() }
        await model.refreshHistoryPresentation()
        XCTAssertEqual(unchanged.count, 0, "A sync with unchanged store state must not invalidate the main window every sample.")
        let before = model.storageBytes
        await store.ingest(Snapshot(timestamp: Date(), availability: .available))
        let changed = ChangeCount()
        withObservationTracking { _ = model.storageBytes } onChange: { changed.changed() }
        await model.refreshHistoryPresentation()
        XCTAssertNotEqual(model.storageBytes, before)
        XCTAssertEqual(changed.count, 1)
    }

    @MainActor
    func testDefaultMenuAttentionDoesNotObserveUnchangedSnapshots() {
        let model = AppModel()
        var sample = Snapshot.empty
        sample.availability = .available
        sample.system.memory.pressure = .normal
        model.snapshot = sample
        let changes = ChangeCount()
        withObservationTracking { _ = model.pressureAttention } onChange: { changes.changed() }
        sample.system.cpuPercent = 73
        sample.enumeratedCount = 100
        model.snapshot = sample
        XCTAssertFalse(model.pressureAttention)
        XCTAssertEqual(changes.count, 0, "Unchanged menu attention must not invalidate the scene for new process metrics.")
    }

    @MainActor
    func testAttentionTracksOnlyPredicateTransitionsIncludingNestedWrites() {
        let model = AppModel()
        model.snapshot.availability = .available
        let warning = ChangeCount()
        withObservationTracking { _ = model.pressureAttention } onChange: { warning.changed() }
        model.snapshot.system.memory.pressure = .warning
        XCTAssertTrue(model.pressureAttention)
        XCTAssertEqual(warning.count, 1)
        let stillAttention = ChangeCount()
        withObservationTracking { _ = model.pressureAttention } onChange: { stillAttention.changed() }
        model.snapshot.system.memory.pressure = .critical
        XCTAssertTrue(model.pressureAttention)
        XCTAssertEqual(stillAttention.count, 0)
        let unavailable = ChangeCount()
        withObservationTracking { _ = model.pressureAttention } onChange: { unavailable.changed() }
        model.snapshot.availability = .unavailable
        XCTAssertFalse(model.pressureAttention)
        XCTAssertEqual(unavailable.count, 1)
        model.snapshot = .empty
        XCTAssertFalse(model.pressureAttention)
    }

    @MainActor
    func testNumericMenuStillUpdatesFromNewMeasurements() {
        let model = AppModel()
        model.settings.numericMenuMetric = "cpu"
        model.snapshot.system.cpuPercent = 10
        let oldTitle = model.menuTitle
        let changes = ChangeCount()
        withObservationTracking { _ = model.menuTitle } onChange: { changes.changed() }
        model.snapshot.system.cpuPercent = 80
        XCTAssertNotEqual(model.menuTitle, oldTitle)
        XCTAssertEqual(changes.count, 1)
        model.settings.numericMenuMetric = "memory"
        XCTAssertEqual(model.menuTitle, "—", "Unavailable data is a dash, never zero or a status word")
        model.snapshot.availability = .available
        XCTAssertEqual(model.menuTitle, "—")
        model.snapshot.system.memory.appMemory = 4 * 1_073_741_824
        model.snapshot.system.memory.wired = 2 * 1_073_741_824
        model.snapshot.system.memory.compressed = 1_073_741_824
        XCTAssertEqual(model.menuTitle, bytes(7 * 1_073_741_824))
        model.snapshot.system.memory.pressure = .warning
        XCTAssertEqual(model.menuTitle, bytes(7 * 1_073_741_824), "Pressure is shown by the icon, not as menu text")
        XCTAssertTrue(model.menuAccessibilityValue.contains("Warning"))
        model.settings.numericMenuMetric = "both"
        XCTAssertEqual(model.menuTitle, compactPercent(80) + " · " + bytes(7 * 1_073_741_824))
    }

    @MainActor
    func testIconOnlyMenuLabelDoesNotObservePerSampleMetrics() {
        let model = AppModel()
        var sample = Snapshot.empty
        sample.availability = .available
        sample.system.memory.pressure = .normal
        model.snapshot = sample
        let changes = ChangeCount()
        withObservationTracking { _ = model.menuTitle; _ = model.menuAccessibilityValue; _ = model.pressureAttention } onChange: { changes.changed() }
        sample.system.cpuPercent = 73
        sample.system.memory.appMemory = 1; sample.system.memory.wired = 1; sample.system.memory.compressed = 1
        model.snapshot = sample
        XCTAssertEqual(changes.count, 0, "Icon-only mode must not re-render the menu bar label for new measurements")
        XCTAssertTrue(model.menuAccessibilityValue.contains("Normal"))
        let pressure = ChangeCount()
        withObservationTracking { _ = model.menuAccessibilityValue } onChange: { pressure.changed() }
        sample.system.memory.pressure = .warning
        model.snapshot = sample
        XCTAssertEqual(pressure.count, 1, "A pressure change still updates the spoken value")
    }
    func testListenerCountMatchesPortsRows() {
        func process(_ pid: Int32, _ endpoints: [Endpoint]) -> ProcessSample {
            ProcessSample(identity: .init(bootID: "b", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/x", name: "x",
                          applicationID: "x", applicationName: "x", groupingReason: "test", endpoints: endpoints)
        }
        let dual = process(1, [.init(address: "127.0.0.1", port: 3000, family: "IPv4", scope: "Loopback"), .init(address: "::1", port: 3000, family: "IPv6", scope: "Loopback")])
        let other = process(2, [.init(address: "0.0.0.0", port: 3000, family: "IPv4", scope: "All interfaces")])
        XCTAssertEqual(OverviewPresentation.listenerCount([dual, other]), 2, "Dual-stack counts once; a second owner of the same port counts again")
    }
    func testPressureDetailUsesOnlyMeasuredFigures() {
        var memory = MemorySnapshot()
        XCTAssertEqual(memoryPressureDetail(memory), "Measurements unavailable")
        memory.compressed = 1_048_576
        XCTAssertEqual(memoryPressureDetail(memory), "\(bytes(memory.compressed)) compressed")
        memory.swapUsed = 0
        XCTAssertEqual(memoryPressureDetail(memory), "\(bytes(memory.compressed)) compressed · \(bytes(0)) swap used")
    }

    @MainActor
    func testClearHistoryResetsAttention() async {
        let model = AppModel()
        model.snapshot.availability = .available
        model.snapshot.system.memory.pressure = .critical
        XCTAssertTrue(model.pressureAttention)
        await model.clearHistory()
        XCTAssertFalse(model.pressureAttention)
    }
}

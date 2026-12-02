import XCTest
@testable import AmidApp
@testable import AmidCore

/// Once quit begins, the store has been flushed and its RAM cleared; nothing may sample or ingest again.
final class QuitLifecycleTests: XCTestCase {
    @MainActor
    func testRefreshDoesNotSampleOnceQuitBegins() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-quit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider())
        await store.updateSettings(.init(retention: .week))
        let model = AppModel(store: store, arguments: ["Amid"])
        model.settings.retention = .week
        await model.prepareToQuit()
        await model.refresh()
        let state = await store.state()
        XCTAssertTrue(state.recentSnapshots.isEmpty, "No snapshot reaches the store after quit begins.")
        XCTAssertTrue(model.snapshot.processes.isEmpty)
    }
}

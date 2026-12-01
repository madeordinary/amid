import XCTest
@testable import AmidApp
import AmidCore

/// B5: store failures and transient UI failures have separate lifetimes and recovery actions.
final class ErrorPresentationTests: XCTestCase {
    @MainActor
    func testStoreSyncKeepsUnrelatedUIErrorsAndReportsStoreErrorsSeparately() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-error-presentation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: HistoryStore(directory: directory, keyProvider: EphemeralHistoryKeyProvider()))
        model.settings.retention = .week
        await model.saveSettings()
        model.error = "Launch at login could not be changed."
        await model.refreshHistoryPresentation()
        XCTAssertEqual(model.error, "Launch at login could not be changed.", "A routine store sync must not wipe an unrelated error")
        XCTAssertNil(model.storeError, "A healthy store reports no store error")
        model.dismissError()
        XCTAssertNil(model.error)
    }
}

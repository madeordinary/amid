import XCTest
@testable import AmidApp
@testable import AmidCore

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
    @MainActor
    func testAlertHeadlinesNameTheirSubjectAndUseAliases() {
        let model = AppModel()
        func event(_ category: AlertCategory, entity: String, name: String?) -> AlertEvent {
            var value = AlertEvent(id: UUID(), category: category, entityID: entity, title: category.title, detail: "", startedAt: Date(), updatedAt: Date(), recoveredAt: nil, notificationEligible: false)
            value.entityName = name
            return value
        }
        XCTAssertEqual(model.alertHeadline(event(.appCPU, entity: "bundle:/Applications/Xcode.app", name: "Xcode")), AlertCategory.appCPU.title + " · Xcode")
        model.settings.aliases["bundle:/Applications/Xcode.app"] = "Builds"
        XCTAssertEqual(model.alertHeadline(event(.appCPU, entity: "bundle:/Applications/Xcode.app", name: "Xcode")), AlertCategory.appCPU.title + " · Builds")
        XCTAssertEqual(model.alertHeadline(event(.diskCapacity, entity: "/", name: "Macintosh HD")), AlertCategory.diskCapacity.title + " · Macintosh HD")
        XCTAssertEqual(model.alertHeadline(event(.memoryPressure, entity: "system", name: nil)), AlertCategory.memoryPressure.title)
        XCTAssertTrue(model.storeErrorRecoverable)
    }
}

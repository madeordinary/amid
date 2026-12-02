import XCTest
@testable import AmidCore

final class UpdatePolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testWeeklyCheckRunsOnlyWhenChosenUnblockedAndAWeekHasPassed() {
        XCTAssertFalse(UpdateSchedule.isDue(enabled: false, lastAttempt: nil, now: now, blocked: false), "Off by default means never.")
        XCTAssertTrue(UpdateSchedule.isDue(enabled: true, lastAttempt: nil, now: now, blocked: false), "The first check after choosing it.")
        XCTAssertFalse(UpdateSchedule.isDue(enabled: true, lastAttempt: nil, now: now, blocked: true), "Paused, locked, asleep, clearing or quitting.")
        XCTAssertFalse(UpdateSchedule.isDue(enabled: true, lastAttempt: now.addingTimeInterval(-6.9 * 86_400), now: now, blocked: false))
        XCTAssertTrue(UpdateSchedule.isDue(enabled: true, lastAttempt: now.addingTimeInterval(-7 * 86_400), now: now, blocked: false))
        XCTAssertTrue(UpdateSchedule.isDue(enabled: true, lastAttempt: now.addingTimeInterval(3600), now: now, blocked: false),
                      "A clock set back after a check does not postpone the next one.")
    }

    func testPreviewBuildsAcceptPreviewsAndStableBuildsDoNot() {
        XCTAssertEqual(UpdateChannel.allowed(releaseChannel: "preview"), ["preview"])
        XCTAssertEqual(UpdateChannel.allowed(releaseChannel: nil), [])
        XCTAssertEqual(UpdateChannel.allowed(releaseChannel: "stable"), [])
    }
}

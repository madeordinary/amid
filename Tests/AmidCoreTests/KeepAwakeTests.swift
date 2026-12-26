import XCTest
import IOKit.pwr_mgt
@testable import AmidCore

final class KeepAwakeTests: XCTestCase, @unchecked Sendable {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private var night: KeepAwakeSession { KeepAwakeSession(startedAt: base, endsAt: base.addingTimeInterval(8 * 3600)) }
    private func battery(_ percent: Double?, heat: PowerReading.Heat? = .nominal, on: Bool? = true) -> PowerReading { PowerReading(onBattery: on, batteryPercent: percent, heat: heat, hasBattery: true) }
    private let desktop = PowerReading(onBattery: nil, batteryPercent: nil, heat: .nominal, hasBattery: false)
    private func after(_ seconds: Double) -> Date { base.addingTimeInterval(seconds) }

    func testATimedSessionEndsAndNeverRunsPastADay() {
        var policy = KeepAwakePolicy()
        XCTAssertNil(policy.evaluate(night, reading: desktop, now: after(8 * 3600 - 1), elapsed: 8 * 3600 - 1))
        XCTAssertEqual(policy.evaluate(night, reading: desktop, now: after(8 * 3600), elapsed: 8 * 3600), .timeReached)
        XCTAssertEqual(KeepAwakeSession(startedAt: base, endsAt: .distantFuture).endsAt, after(25 * 3600))
        let backwards = KeepAwakeSession(startedAt: base, endsAt: after(-60))
        XCTAssertEqual(policy.evaluate(backwards, reading: desktop, now: base, elapsed: 0), .timeReached)
    }
    func testTheBatteryFloorEndsItOnlyOnBattery() {
        var policy = KeepAwakePolicy(batteryFloor: 20)
        XCTAssertNil(policy.evaluate(night, reading: battery(21), now: base, elapsed: 0))
        XCTAssertEqual(policy.evaluate(night, reading: battery(20), now: base, elapsed: 0), .lowBattery(percent: 20))
        XCTAssertNil(policy.evaluate(night, reading: battery(5, on: false), now: base, elapsed: 0), "Charging")
        XCTAssertEqual(policy.evaluate(night, reading: battery(5, on: nil), now: base, elapsed: 0), .lowBattery(percent: 5), "An unknown source counts as battery")
        XCTAssertEqual(KeepAwakePolicy(batteryFloor: 0).batteryFloor, 10); XCTAssertEqual(KeepAwakePolicy(batteryFloor: 99).batteryFloor, 50)
    }
    func testCriticalHeatEndsItAnywhereAndSustainedHeatOnlyOnBattery() {
        var policy = KeepAwakePolicy()
        XCTAssertEqual(policy.evaluate(night, reading: battery(90, heat: .critical, on: false), now: base, elapsed: 0), .heat)
        XCTAssertNil(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(0), elapsed: 0))
        XCTAssertNil(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(599), elapsed: 599))
        XCTAssertNil(policy.evaluate(night, reading: battery(90, heat: .fair), now: after(600), elapsed: 600), "Cooling down starts the count again")
        XCTAssertNil(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(601), elapsed: 601))
        XCTAssertEqual(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(1201), elapsed: 1201), .heat)
        var plugged = KeepAwakePolicy()
        for second in stride(from: 0.0, through: 7200, by: 600) { XCTAssertNil(plugged.evaluate(night, reading: battery(90, heat: .serious, on: false), now: after(second), elapsed: second)) }
    }
    func testMissingReadingsEndItOnBatteryAfterFiveMinutes() {
        for missing in [battery(nil), battery(80, heat: nil), battery(80, on: nil)] {
            var policy = KeepAwakePolicy()
            XCTAssertNil(policy.evaluate(night, reading: missing, now: after(0), elapsed: 0)); XCTAssertNil(policy.evaluate(night, reading: missing, now: after(299), elapsed: 299))
            XCTAssertEqual(policy.evaluate(night, reading: missing, now: after(300), elapsed: 300), .noPowerReading)
        }
        var recovered = KeepAwakePolicy()
        XCTAssertNil(recovered.evaluate(night, reading: battery(nil), now: after(0), elapsed: 0)); XCTAssertNil(recovered.evaluate(night, reading: battery(80), now: after(200), elapsed: 200))
        XCTAssertNil(recovered.evaluate(night, reading: battery(nil), now: after(400), elapsed: 400))
        var noBattery = KeepAwakePolicy()
        XCTAssertNil(noBattery.evaluate(night, reading: .init(onBattery: nil, batteryPercent: nil, heat: nil, hasBattery: false), now: after(3600), elapsed: 3600))
    }
    func testUntilAnHourIsTheNextOneEvenAcrossAClockChange() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date { try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: month, day: day, hour: hour, minute: minute))) }
        XCTAssertEqual(KeepAwakeSession.until(hour: 7, after: try date(1, 10, 23), calendar: calendar), try date(1, 11, 7))
        XCTAssertEqual(KeepAwakeSession.until(hour: 7, after: try date(1, 10, 6, 59), calendar: calendar), try date(1, 10, 7))
        XCTAssertEqual(KeepAwakeSession.until(hour: 7, after: try date(1, 10, 7), calendar: calendar), try date(1, 11, 7))
        let spring = try XCTUnwrap(KeepAwakeSession.until(hour: 7, after: try date(3, 13, 23), calendar: calendar))
        XCTAssertEqual(spring, try date(3, 14, 7)); XCTAssertEqual(spring.timeIntervalSince(try date(3, 13, 23)), 7 * 3600, "The night the clocks go forward is an hour shorter")
        let autumn = try date(11, 6, 7), next = try XCTUnwrap(KeepAwakeSession.until(hour: 7, after: autumn, calendar: calendar)); XCTAssertEqual(next, try date(11, 7, 7))
        XCTAssertEqual(KeepAwakeSession(startedAt: autumn, endsAt: next).endsAt, next, "Until 7 AM is 25 hours away on the morning before the clocks go back")
        XCTAssertEqual(KeepAwakeSession.until(hour: 22, minute: 45, after: try date(1, 10, 22, 45), calendar: calendar), try date(1, 11, 22, 45))
    }
    /// Real, but harmless: an idle-sleep hold of this test process, gone when it is released.
    @MainActor func testTheRealHoldIsTakenExtendedAndReleased() throws {
        func held() -> [[String: Any]] {
            var all: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess, let owners = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
            return (owners[NSNumber(value: getpid())] ?? []).filter { $0[kIOPMAssertionNameKey] as? String == "Amid keep awake" }
        }
        let hold = IOKitPowerAssertion()
        guard hold.hold(for: 30, display: false) == .held else { throw XCTSkip("macOS refused a power assertion here") }
        XCTAssertEqual(held().count, 1); XCTAssertEqual(held().first?[kIOPMAssertionTypeKey] as? String, kIOPMAssertPreventUserIdleSystemSleep)
        XCTAssertEqual(hold.hold(for: 60, display: false), .held); XCTAssertEqual(held().count, 1, "Extending never leaves a second hold behind")
        hold.release(); XCTAssertTrue(held().isEmpty)
        // An expired hold is taken again, and says so.
        XCTAssertEqual(hold.hold(for: 0.2, display: false), .held, "The last moment of a session is not a refusal")
        for _ in 0..<50 where !held().isEmpty { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertTrue(held().isEmpty); XCTAssertEqual(hold.hold(for: 30, display: false), .retaken); XCTAssertEqual(held().count, 1)
        // The display is a second hold, dropped without touching the first.
        XCTAssertEqual(hold.hold(for: 30, display: true), .held)
        XCTAssertEqual(Set(held().compactMap { $0[kIOPMAssertionTypeKey] as? String }), [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep])
        XCTAssertEqual(hold.hold(for: 30, display: true), .held); XCTAssertEqual(held().count, 2)
        XCTAssertEqual(hold.hold(for: 30, display: false), .held); XCTAssertEqual(held().compactMap { $0[kIOPMAssertionTypeKey] as? String }, [kIOPMAssertPreventUserIdleSystemSleep])
        XCTAssertEqual(hold.hold(for: 30, display: true), .held); hold.release(); hold.release(); XCTAssertTrue(held().isEmpty)
    }
    func testTheBatteryFloorIsSavedAndStaysInRange() throws {
        var settings = HistorySettings(); XCTAssertEqual(settings.keepAwakeBatteryFloor, 20); settings.keepAwakeBatteryFloor = 40; XCTAssertFalse(settings.keepAwakeDisplay); settings.keepAwakeDisplay = true
        XCTAssertEqual(try JSONDecoder().decode(HistorySettings.self, from: JSONEncoder().encode(settings)).keepAwakeBatteryFloor, 40)
        XCTAssertTrue(try JSONDecoder().decode(HistorySettings.self, from: JSONEncoder().encode(settings)).keepAwakeDisplay)
        let earlier = try JSONDecoder().decode(HistorySettings.self, from: Data("{}".utf8)); XCTAssertEqual(earlier.keepAwakeBatteryFloor, 20, "Settings saved by an earlier build"); XCTAssertFalse(earlier.keepAwakeDisplay)
        var policy = KeepAwakePolicy(); policy.batteryFloor = 3; XCTAssertEqual(policy.batteryFloor, 10); policy.batteryFloor = 99; XCTAssertEqual(policy.batteryFloor, 50)
    }
    func testAChangedClockNeitherStretchesNorStallsALimit() {
        var policy = KeepAwakePolicy()
        XCTAssertEqual(night.remaining(now: after(-7200), elapsed: 3600), 7 * 3600, "The length asked for still holds")
        XCTAssertEqual(night.remaining(now: after(7 * 3600), elapsed: 3600), 3600, "The end time still holds")
        XCTAssertEqual(policy.evaluate(night, reading: desktop, now: after(3600), elapsed: 8 * 3600), .timeReached)
        XCTAssertNil(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(3600), elapsed: 3600))
        XCTAssertNil(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(7200), elapsed: 3700), "A clock set forward is not an hour of heat")
        XCTAssertEqual(policy.evaluate(night, reading: battery(90, heat: .serious), now: after(-7200), elapsed: 4200), .heat)
    }
}

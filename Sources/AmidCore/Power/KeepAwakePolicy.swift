import Foundation

/// A period in which Amid asks macOS not to idle-sleep. It always has an end; there is no "forever".
public struct KeepAwakeSession: Equatable, Sendable {
    public static let longest: TimeInterval = 24 * 3600
    public let startedAt: Date
    public let endsAt: Date
    public init(startedAt: Date, endsAt: Date) {
        self.startedAt = startedAt
        self.endsAt = min(max(endsAt, startedAt), startedAt.addingTimeInterval(Self.longest))
    }
    /// Until the end time or the length asked for, whichever comes first. They differ only after the clock was changed.
    public func remaining(now: Date, elapsed: TimeInterval) -> TimeInterval {
        min(endsAt.timeIntervalSince(now), endsAt.timeIntervalSince(startedAt) - elapsed)
    }
    /// The next time the wall clock reads `hour`: today, or tomorrow when that has passed.
    public static func until(hour: Int, after now: Date, calendar: Calendar = .current) -> Date? {
        calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: 0, second: 0), matchingPolicy: .nextTime)
    }
}

public enum KeepAwakeEnd: Equatable, Sendable {
    case timeReached, stopped, lowBattery(percent: Int), heat, noPowerReading, refused, slept
}

/// What the safety rules look at. Nil means macOS gave no reading, which is never taken as "fine" on battery.
public struct PowerReading: Equatable, Sendable {
    public enum Heat: Int, Sendable { case nominal, fair, serious, critical }
    public var onBattery: Bool?
    public var batteryPercent: Double?
    public var heat: Heat?
    /// False on a Mac without an internal battery, which cannot run down.
    public var hasBattery: Bool
    public init(onBattery: Bool?, batteryPercent: Double?, heat: Heat?, hasBattery: Bool) {
        self.onBattery = onBattery; self.batteryPercent = batteryPercent; self.heat = heat; self.hasBattery = hasBattery
    }
}

/// Decides when a session must end. Pure, so every rule is tested without touching the Mac's power state.
public struct KeepAwakePolicy: Sendable {
    public static let batteryFloors = 10...50, defaultBatteryFloor = 20
    /// Sustained heat ends a session only on battery. Plugged in, macOS slows the Mac by itself.
    static let seriousHeatLimit: TimeInterval = 600
    static let missingReadingLimit: TimeInterval = 300
    public var batteryFloor: Int { didSet { batteryFloor = Self.allowed(batteryFloor) } }
    /// Seconds into the session, so a changed clock cannot stretch or cut a limit.
    private var seriousSince: TimeInterval?
    private var missingSince: TimeInterval?
    public init(batteryFloor: Int = defaultBatteryFloor) { self.batteryFloor = Self.allowed(batteryFloor) }
    private static func allowed(_ floor: Int) -> Int { min(max(floor, batteryFloors.lowerBound), batteryFloors.upperBound) }

    /// A new end time does not make a hot Mac cooler: what was counted during the session it replaces still counts.
    public mutating func sessionReplaced(after elapsed: TimeInterval) {
        seriousSince = seriousSince.map { $0 - elapsed }; missingSince = missingSince.map { $0 - elapsed }
    }
    /// Nil while the session may continue. `elapsed` is measured on a clock nobody can set.
    public mutating func evaluate(_ session: KeepAwakeSession, reading: PowerReading, now: Date, elapsed: TimeInterval) -> KeepAwakeEnd? {
        guard session.remaining(now: now, elapsed: elapsed) > 0 else { return .timeReached }
        if reading.heat == .critical { return .heat }
        // An unknown power source on a Mac with a battery is treated as running on battery.
        let draining = reading.hasBattery && reading.onBattery != false
        guard draining else { seriousSince = nil; missingSince = nil; return nil }
        if let percent = reading.batteryPercent, percent <= Double(batteryFloor) { return .lowBattery(percent: Int(percent)) }
        if reading.heat == .serious {
            let since = seriousSince ?? elapsed; seriousSince = since
            if elapsed - since >= Self.seriousHeatLimit { return .heat }
        } else { seriousSince = nil }
        if reading.batteryPercent == nil || reading.onBattery == nil || reading.heat == nil {
            let since = missingSince ?? elapsed; missingSince = since
            if elapsed - since >= Self.missingReadingLimit { return .noPowerReading }
        } else { missingSince = nil }
        return nil
    }
}

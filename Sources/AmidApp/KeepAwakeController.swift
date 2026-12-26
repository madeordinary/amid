import Foundation
import Observation
import AmidCore

/// The lengths Amid offers.
enum KeepAwakeChoice: CaseIterable, Identifiable {
    case halfHour, oneHour, twoHours, fourHours, eightHours, morning, indefinitely
    var id: Self { self }
    private static let morningHour = 7
    /// Nil when only turning it off, or a safety rule, ends it.
    func end(after now: Date) -> Date? {
        switch self {
        case .halfHour: now.addingTimeInterval(1800)
        case .twoHours: now.addingTimeInterval(2 * 3600)
        case .indefinitely: nil
        case .oneHour: now.addingTimeInterval(3600)
        case .fourHours: now.addingTimeInterval(4 * 3600)
        case .eightHours: now.addingTimeInterval(8 * 3600)
        case .morning: KeepAwakeSession.until(hour: Self.morningHour, after: now) ?? now.addingTimeInterval(8 * 3600)
        }
    }
    var title: String {
        switch self {
        case .halfHour: localized("30 min")
        case .oneHour: localized("1 hour")
        case .twoHours: localized("2 hours")
        case .fourHours: localized("4 hours")
        case .eightHours: localized("8 hours")
        case .morning: localizedFormat("Until %@", (end(after: Date()) ?? Date()).formatted(.dateTime.hour()))
        case .indefinitely: localized("Indefinitely")
        }
    }
}

/// Runs one keep-awake session. It has its own timer because monitoring stops on pause and screen lock, and a session must
/// not. Kept in memory only: after a quit or a crash the Mac sleeps normally again.
@MainActor @Observable
final class KeepAwakeController {
    private(set) var session: KeepAwakeSession?
    /// When it will really end: before the session's own end time only while the clock is set back. Nil also while it runs indefinitely.
    private(set) var endsAt: Date?
    /// Why the last session ended, until the next one starts.
    private(set) var lastEnd: KeepAwakeEnd?
    /// macOS dropped the hold during the session and Amid had to take it again, so the Mac may have slept.
    private(set) var interrupted = false
    /// The length picked for the running session.
    private(set) var choice: KeepAwakeChoice?
    /// Without an internal battery, the battery and lid rules have nothing to say.
    @ObservationIgnored private(set) lazy var hasBattery = power().hasBattery
    @ObservationIgnored private var sawBattery = false
    /// A Mac that has shown a battery still has one when macOS lists none for a moment.
    private func power() -> PowerReading {
        let now = reading()
        if now.hasBattery { sawBattery = true }
        return now.hasBattery || !sawBattery ? now : PowerReading(onBattery: nil, batteryPercent: nil, heat: now.heat, hasBattery: true)
    }
    @ObservationIgnored private var policy = KeepAwakePolicy()
    @ObservationIgnored private var display = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let holder: any PowerAssertionHolding
    @ObservationIgnored private let reading: @MainActor () -> PowerReading
    @ObservationIgnored private let clock: @MainActor () -> Date
    /// Seconds that keep counting through sleep and that changing the clock does not move.
    @ObservationIgnored private let steadyClock: @MainActor () -> TimeInterval
    @ObservationIgnored private var steadyStart: TimeInterval = 0
    static let checkInterval: TimeInterval = 30
    /// Longer than a check, so a slow one changes nothing; short enough that a hung Amid soon lets the Mac sleep.
    static let holdLength: TimeInterval = 600

    init(holder: any PowerAssertionHolding = IOKitPowerAssertion(), reading: @escaping @MainActor () -> PowerReading = { .current() }, clock: @escaping @MainActor () -> Date = { Date() },
         steadyClock: @escaping @MainActor () -> TimeInterval = { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }) {
        self.holder = holder; self.reading = reading; self.clock = clock; self.steadyClock = steadyClock
    }
    func start(_ choice: KeepAwakeChoice, batteryFloor: Int, display: Bool = false) {
        start(until: choice.end(after: clock()), batteryFloor: batteryFloor, display: display)
        if session != nil { self.choice = choice }
    }
    /// These apply to the running session at once, and together: half of a change must not end it.
    func update(batteryFloor: Int, display: Bool) { policy.batteryFloor = batteryFloor; self.display = display; check() }
    /// Starts a session, or replaces the running one's end time. Without an end it runs until turned off.
    func start(until end: Date?, batteryFloor: Int, display: Bool = false) {
        timer?.cancel(); self.display = display
        let now = clock(), steady = steadyClock()
        if session == nil { policy = KeepAwakePolicy() } else { policy.sessionReplaced(after: steady - steadyStart) }
        policy.batteryFloor = batteryFloor; steadyStart = steady
        let session = KeepAwakeSession(startedAt: now, endsAt: end); self.session = session; endsAt = session.endsAt; lastEnd = nil; interrupted = false; choice = nil
        check()
        // A hold left over from the session this replaces says nothing about the new one.
        interrupted = false
        guard self.session != nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let left = self?.timeLeft else { return }
                let wait = max(0.05, min(Self.checkInterval, left))
                // Never later than the end, so "awake" is not shown after the hold is over.
                try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(max(0, min(5, left - wait))))
                guard !Task.isCancelled else { return }
                self?.check()
            }
        }
    }
    func stop() { if session != nil { end(.stopped) } }
    /// Someone put the Mac to sleep, or closed its lid. It must not be held awake again when it wakes by itself.
    func macWillSleep() { if session != nil { end(.slept) } }
    /// One check: the rules first, then the hold. "Awake" is shown only while macOS confirms it.
    func check() {
        guard let session else { return }
        let now = clock(), elapsed = steadyClock() - steadyStart
        if let reason = policy.evaluate(session, reading: power(), now: now, elapsed: elapsed) { end(reason); return }
        let left = session.remaining(now: now, elapsed: elapsed)
        let realEnd = session.endsAt.map { $0.timeIntervalSince(now) > left + 1 ? now.addingTimeInterval(left) : $0 }
        if endsAt != realEnd { endsAt = realEnd }
        switch holder.hold(for: min(Self.holdLength, left), display: display) {
        case .held: break
        case .retaken: interrupted = true
        case .refused: end(.refused)
        }
    }
    private var timeLeft: TimeInterval? { session.map { $0.remaining(now: clock(), elapsed: steadyClock() - steadyStart) } }
    private func end(_ reason: KeepAwakeEnd) {
        timer?.cancel(); timer = nil
        holder.release(); session = nil; endsAt = nil; choice = nil; lastEnd = reason
    }
}

import CAmid
import Foundation

/// Notices that the Mac's clock was moved. Saved history is deleted by date, and a wrong date must not delete it for
/// good. A clock nobody can set says how much time has really passed since the last look.
struct ClockWatch: Codable, Equatable, Sendable {
    struct Reading: Sendable {
        var wall: Date
        /// Seconds since this Mac started, sleep included.
        var steady: TimeInterval
        var boot: String
        static func now() -> Reading { Reading(wall: Date(), steady: TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000, boot: session) }
        private static let session: String = {
            var buffer = [CChar](repeating: 0, count: 64)
            guard amid_boot(&buffer, Int32(buffer.count)) == 0 else { return UUID().uuidString }
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }()
    }
    /// The shortest retention is a day, so an hour's jump deletes only what was about to expire.
    static let tolerance: TimeInterval = 3600
    /// A date that stays for a day is taken as the right one.
    static let patience: TimeInterval = 86_400
    private var boot: String
    private var wall: Date
    private var steady: TimeInterval
    private var aheadSince: TimeInterval?
    private var behindSince: TimeInterval?

    init(_ reading: Reading) { boot = reading.boot; wall = reading.wall; steady = reading.steady }
    /// Seconds the clock is ahead without that time having passed; 0 while it can be trusted. Across a restart nothing
    /// can be compared, and the date is believed. A clock set back also has to stay before it counts: believed at once, the
    /// right date after it would look ahead, and history would stay longer than chosen.
    mutating func lead(_ now: Reading) -> TimeInterval {
        let ahead = now.wall.timeIntervalSince(wall) - (now.steady - steady)
        let since = (ahead > 0 ? aheadSince : behindSince) ?? now.steady
        // A sample can be older than the last look, and is judged by its own time all the same.
        guard now.boot == boot, abs(ahead) > Self.tolerance, now.steady - since < Self.patience else { self = Self(now); return 0 }
        aheadSince = ahead > 0 ? since : nil; behindSince = ahead > 0 ? nil : since
        return max(0, ahead)
    }
}

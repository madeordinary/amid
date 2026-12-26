import Foundation

/// Time that really passed between samples. Setting the Mac's clock doesn't move it when the samples say how much that was.
struct SampleClock: Sendable {
    /// Seconds since the first sample.
    private(set) var time: TimeInterval = 0
    private var last: (wall: Date, steady: TimeInterval?)?
    /// More than this and the clock was set, not corrected by a little.
    static let tolerance: TimeInterval = 45
    /// What passes until the next sample is not counted.
    mutating func pause() { last = nil }
    /// Moves on to this sample. True when the Mac's own clock was set meanwhile, so dates from before say nothing now.
    @discardableResult mutating func advance(to snapshot: Snapshot) -> Bool {
        defer { last = (snapshot.timestamp, snapshot.steadyTime) }
        guard let last else { return false }
        let shown = snapshot.timestamp.timeIntervalSince(last.wall)
        guard let before = last.steady, let steady = snapshot.steadyTime, steady >= before else { time += max(0, shown); return shown < 0 }
        time += steady - before
        return abs(shown - (steady - before)) > Self.tolerance
    }
}

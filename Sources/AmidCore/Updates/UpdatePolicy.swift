import Foundation

/// What the update controls show. Checks read only Amid's signed update feed; installing starts only after a click.
public enum UpdateStatus: Equatable, Sendable {
    /// This build has no updater (verification launches, or a build without one).
    case unavailable
    case idle
    case checking
    case upToDate
    case available(version: String, build: String)
    case failed
}

/// When Amid may look for an update on its own. Nothing runs unless the person chose weekly checks, and the app blocks
/// checks while monitoring is paused, the screen is locked, the Mac sleeps, history is being cleared or the app quits.
public enum UpdateSchedule {
    public static let interval: TimeInterval = 7 * 86_400
    public static func isDue(enabled: Bool, lastAttempt: Date?, now: Date, blocked: Bool) -> Bool {
        guard enabled, !blocked else { return false }
        guard let lastAttempt else { return true }
        // A clock set back after a check must not postpone the next check for the size of the jump.
        return lastAttempt > now || now.timeIntervalSince(lastAttempt) >= interval
    }
}

/// Update channels a build accepts. Preview builds take preview and stable releases; stable builds take stable only.
public enum UpdateChannel {
    public static let preview = "preview"
    public static func allowed(releaseChannel: String?) -> Set<String> { releaseChannel == preview ? [preview] : [] }
}

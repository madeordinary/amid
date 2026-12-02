import Foundation

/// What the update controls show. Checks read only Amid's signed update feed; installing starts only after a click.
public enum UpdateStatus: Equatable, Sendable {
    /// This build has no updater (verification launches, or a build without one).
    case unavailable
    case idle
    case checking
    case upToDate
    case available(version: String, build: String)
    /// The person chose Skip This Version in the install window. Check Now shows it again.
    case skipped(version: String, build: String)
    /// A newer build exists but cannot run on this Mac.
    case incompatible
    case failed
}

/// The update a check found, kept across launches so a found update stays offered until it is installed or skipped.
public struct UpdateOffer: Equatable, Sendable {
    public let version: String
    public let build: String
    public init(version: String, build: String) { self.version = version; self.build = build }
    /// Offered only while it is newer than the running build; builds are whole numbers.
    public func isNewer(than currentBuild: String?) -> Bool {
        guard let offered = Int(build), let current = currentBuild.flatMap({ Int($0) }) else { return false }
        return offered > current
    }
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

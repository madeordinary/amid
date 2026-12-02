import Foundation
import AmidCore

/// The updater the app drives. A Sparkle-backed implementation reads Amid's signed feed for `probe()` and runs an install
/// session for `install()`; until one is linked, the app has none and shows that this build has no updater.
@MainActor
protocol UpdateService: AnyObject {
    /// Metadata-only check of the signed feed; downloads nothing. A check the person started also shows a build they
    /// skipped earlier; the weekly check does not.
    func probe(userInitiated: Bool)
    /// Starts an install session after the person asked. Sparkle verifies the signature and asks again before relaunching.
    func install()
    /// Status changes from probes and install sessions.
    var onStatus: ((UpdateStatus) -> Void)? { get set }
    /// Whether the app can quit for a relaunch now; the service holds a pending relaunch until this is true.
    var readyToRelaunch: (() -> Bool)? { get set }
    /// Runs a relaunch the service held, once, if the app has become ready.
    func resumeIfReady()
}

/// What update checks and installs send and receive, shown beside every update control.
enum UpdateDisclosure {
    static let check = localized("A check downloads Amid's signed update feed from raw.githubusercontent.com. It sends your IP address and the Amid and Sparkle versions; never history, processes or projects.")
    static let install = localized("Install downloads the update from GitHub (github.com and its release-asset servers) only after you click, verifies its signature, and asks before restarting Amid.")
    static func status(_ status: UpdateStatus) -> String {
        switch status {
        case .unavailable: localized("Not available in this build")
        case .idle: localized("Not checked yet")
        case .checking: localized("Checking…")
        case .upToDate: localized("Amid is up to date")
        case let .available(version, build): localizedFormat("Amid %@ (%@) is available", version, build)
        case let .skipped(version, build): localizedFormat("Skipped Amid %@ (%@). Check Now shows it again.", version, build)
        case .incompatible: localized("A newer Amid needs a different version of macOS")
        case .failed: localized("Couldn't check for updates")
        }
    }
}

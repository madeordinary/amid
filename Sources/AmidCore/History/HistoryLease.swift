import Foundation
import Darwin

/// Held for as long as Amid runs. Two copies of the app would each keep their own idea of the store, and the one that saved
/// last would undo the other's exclusions and delete its files. macOS lets go of it when the process ends, however it ends.
public final class HistoryLease: Sendable {
    public enum Claim: Sendable { case held(HistoryLease), taken, unavailable }
    private let descriptor: Int32
    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }
    public static func claim(in directory: URL) -> Claim {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return .unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let taken = errno == EWOULDBLOCK
            close(descriptor)
            return taken ? .taken : .unavailable
        }
        return .held(HistoryLease(descriptor))
    }
}

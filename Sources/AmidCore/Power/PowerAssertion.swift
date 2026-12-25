import Foundation
import IOKit.pwr_mgt

/// `retaken` means an earlier hold had expired or been lost, so the Mac may have slept in between.
public enum PowerHoldResult: Sendable { case held, retaken, refused }

/// Asks macOS to keep the Mac, not its display, from idle sleep.
@MainActor public protocol PowerAssertionHolding: AnyObject {
    /// Takes the hold, or extends the one already held, for `seconds`.
    func hold(for seconds: TimeInterval) -> PowerHoldResult
    func release()
}

/// The hold expires by itself, so a hung Amid stops keeping the Mac awake; macOS drops it at once if Amid exits.
@MainActor public final class IOKitPowerAssertion: PowerAssertionHolding {
    private var id: IOPMAssertionID?
    public init() {}
    public func hold(for seconds: TimeInterval) -> PowerHoldResult {
        let extending = id != nil
        // macOS drops fractions of a second, so a hold for less than one would be over at once.
        let seconds = max(1, seconds.rounded(.up))
        if let id {
            // An expired or lost hold can't be extended; take a new one.
            if IOPMAssertionSetProperty(id, kIOPMAssertionTimeoutKey as CFString, seconds as CFNumber) == kIOReturnSuccess, isActive(id) { return .held }
            release()
        }
        var taken = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithDescription(kIOPMAssertPreventUserIdleSystemSleep as CFString, "Amid keep awake" as CFString, nil, nil, nil,
                                                        seconds, kIOPMAssertionTimeoutActionRelease as CFString, &taken)
        guard result == kIOReturnSuccess else { return .refused }
        id = taken
        guard isActive(taken) else { release(); return .refused }
        return extending ? .retaken : .held
    }
    public func release() { if let id { IOPMAssertionRelease(id) }; id = nil }
    private func isActive(_ id: IOPMAssertionID) -> Bool {
        guard let properties = IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any] else { return false }
        return (properties[kIOPMAssertionLevelKey] as? NSNumber)?.uint32Value == UInt32(kIOPMAssertionLevelOn)
    }
}

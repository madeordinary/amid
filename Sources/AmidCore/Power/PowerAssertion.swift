import Foundation
import IOKit.pwr_mgt

/// `retaken` means an earlier hold had expired or been lost, so the Mac may have slept in between.
public enum PowerHoldResult: Sendable { case held, retaken, refused }

/// Asks macOS to keep the Mac, and its display when asked, from idle sleep.
@MainActor public protocol PowerAssertionHolding: AnyObject {
    /// Takes the hold, or extends the one already held, for `seconds`.
    func hold(for seconds: TimeInterval, display: Bool) -> PowerHoldResult
    func release()
}

/// The hold expires by itself, so a hung Amid stops keeping the Mac awake; macOS drops it at once if Amid exits.
@MainActor public final class IOKitPowerAssertion: PowerAssertionHolding {
    private var system: IOPMAssertionID?, display: IOPMAssertionID?
    public init() {}
    public func hold(for seconds: TimeInterval, display wantsDisplay: Bool) -> PowerHoldResult {
        var results = [take(&system, kIOPMAssertPreventUserIdleSystemSleep, for: seconds)]
        if wantsDisplay { results.append(take(&display, kIOPMAssertPreventUserIdleDisplaySleep, for: seconds)) } else { drop(&display) }
        if results.contains(.refused) { release(); return .refused }
        return results.contains(.retaken) ? .retaken : .held
    }
    public func release() { drop(&system); drop(&display) }
    private func take(_ id: inout IOPMAssertionID?, _ type: String, for seconds: TimeInterval) -> PowerHoldResult {
        let extending = id != nil
        // macOS drops fractions of a second, so a hold for less than one would be over at once.
        let seconds = max(1, seconds.rounded(.up))
        if let held = id {
            // An expired or lost hold can't be extended; take a new one.
            if IOPMAssertionSetProperty(held, kIOPMAssertionTimeoutKey as CFString, seconds as CFNumber) == kIOReturnSuccess, isActive(held) { return .held }
            drop(&id)
        }
        var taken = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithDescription(type as CFString, "Amid keep awake" as CFString, nil, nil, nil,
                                                        seconds, kIOPMAssertionTimeoutActionRelease as CFString, &taken)
        guard result == kIOReturnSuccess else { return .refused }
        id = taken
        guard isActive(taken) else { drop(&id); return .refused }
        return extending ? .retaken : .held
    }
    private func drop(_ id: inout IOPMAssertionID?) { if let id { IOPMAssertionRelease(id) }; id = nil }
    private func isActive(_ id: IOPMAssertionID) -> Bool {
        guard let properties = IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any] else { return false }
        return (properties[kIOPMAssertionLevelKey] as? NSNumber)?.uint32Value == UInt32(kIOPMAssertionLevelOn)
    }
}

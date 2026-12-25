import Foundation
import IOKit.ps

extension PowerReading {
    /// The Mac's power state now. Not taken from a sample: sampling stops while the screen is locked, and a session does not.
    public static func current() -> PowerReading {
        let heat: Heat? = switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: nil
        }
        // Without a list of power sources, whether there is a battery is unknown, and that is treated as having one.
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return PowerReading(onBattery: nil, batteryPercent: nil, heat: heat, hasBattery: true)
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let battery = Sampler.internalBatterySnapshot(description)
            return PowerReading(onBattery: battery.onBattery, batteryPercent: battery.percent, heat: heat, hasBattery: true)
        }
        return PowerReading(onBattery: nil, batteryPercent: nil, heat: heat, hasBattery: false)
    }
}

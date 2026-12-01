import Foundation
import AmidCore

func stopResultDetail(_ result: StopResult) -> String {
    let signals = localizedFormat("Signals sent: %ld.", result.signalsSent)
    let remaining = result.remainingObservationAvailable
        ? localizedFormat("Remaining observed identities: %ld; endpoints: %ld.", result.remainingIdentities.count, result.remainingEndpoints.count)
        : localized("Remaining process and endpoint state is unavailable.")
    var parts = [result.message, signals, remaining]
    if !result.remainingDescendants.isEmpty { parts.append(localizedFormat("Child processes still running, not signalled: %ld.", result.remainingDescendants.count)) }
    if result.descendantsUnknown { parts.append(localized("Child process state is unavailable.")) }
    return parts.joined(separator: " ")
}

func bytes(_ value: UInt64?) -> String {
    guard let value else { return localized("Unavailable") }
    return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory)
}
func percent(_ value: Double?) -> String {
    guard let value, value.isFinite else { return localized("Unavailable") }
    return (value / 100).formatted(.percent.precision(.fractionLength(1)))
}
func memoryPressureLabel(_ pressure: Pressure, availability: Availability) -> String {
    guard availability == .available else { return localized("Unavailable") }
    return pressure == .unknown ? localized("Not reported") : localized(pressure.rawValue.capitalized)
}
/// Text plus a symbol, so pressure never depends on color alone.
func memoryPressureSymbol(_ pressure: Pressure) -> String {
    switch pressure {
    case .normal: "checkmark.circle"
    case .warning: "exclamationmark.triangle"
    case .critical: "exclamationmark.octagon"
    case .unknown: "questionmark.circle"
    }
}

// MARK: One CPU language
// Raw per-process CPU uses 100% per logical core (M-04). Amid shows it two ways, always labelled:
// "% of Mac" divides by the logical cores so app values compare with System CPU; "cores" is the raw value / 100.

/// Share of this Mac's total CPU capacity for a raw (100% = one core) value.
func macShare(_ raw: Double?, cores: Int) -> String {
    guard let raw, raw.isFinite, cores > 0 else { return localized("Unavailable") }
    return percent(raw / Double(cores))
}
/// Raw CPU expressed as cores in use: 100% of one core is 1.00 cores.
func coresText(_ raw: Double?) -> String {
    guard let raw, raw.isFinite else { return localized("Unavailable") }
    let cores = max(0, raw) / 100
    return localizedFormat("%@ cores", cores.formatted(.number.precision(.fractionLength(cores >= 10 ? 1 : 2))))
}
/// Compact whole-percent text for the menu bar, where a changing decimal would jitter.
func compactPercent(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—" }
    return (value / 100).formatted(.percent.precision(.fractionLength(0)))
}

// MARK: Memory
/// "12.7 GB of 16 GB" from Activity Monitor-style memory used.
func memoryUsedDetail(_ memory: MemorySnapshot) -> String {
    guard let used = memory.used else { return localized("Unavailable") }
    guard let physical = memory.physical else { return bytes(used) }
    return localizedFormat("%@ of %@", bytes(used), bytes(physical))
}

// MARK: Names
/// Readable names for well-known shared macOS services. Aliases still win, and the executable name stays in details.
func friendlyGroupName(_ name: String) -> String {
    switch name {
    case "com.apple.WebKit.WebContent": localized("Web content (WebKit, shared)")
    case "com.apple.WebKit.Networking": localized("Web networking (WebKit, shared)")
    case "com.apple.WebKit.GPU": localized("Web graphics (WebKit, shared)")
    case "com.apple.Virtualization.VirtualMachine": localized("Virtual machine (Virtualization)")
    case "WindowServer": localized("WindowServer (display)")
    case "mds_stores": localized("Spotlight index (mds_stores)")
    case "mdworker_shared": localized("Spotlight workers (mdworker)")
    case "kernel_task": localized("macOS kernel (kernel_task)")
    case "backupd": localized("Time Machine (backupd)")
    case "softwareupdated": localized("Software Update (softwareupdated)")
    default: name
    }
}

func memoryPressureDetail(_ memory: MemorySnapshot) -> String {
    let figures = [
        memory.compressed.map { localizedFormat("%@ compressed", bytes($0)) },
        memory.swapUsed.map { localizedFormat("%@ swap used", bytes($0)) }
    ].compactMap { $0 }
    return figures.isEmpty ? localized("Measurements unavailable") : figures.joined(separator: " · ")
}
func batteryPowerDescription(_ battery: BatterySnapshot) -> String {
    if battery.isCharging == true { return localized("Charging") }
    guard let onBattery = battery.onBattery else { return localized("Power source unavailable") }
    return localized(onBattery ? "On battery" : "External power")
}
func historyCadence(_ values: Set<Double>) -> String {
    let measured = values.filter { $0.isFinite && $0 > 0 }
    guard let minimum = measured.min(), let maximum = measured.max() else { return localized("Unavailable") }
    let lower = minimum.formatted(.number.precision(.fractionLength(1)))
    let upper = maximum.formatted(.number.precision(.fractionLength(1)))
    return lower == upper ? localizedFormat("%@ s", lower) : localizedFormat("%@–%@ s", lower, upper)
}
func throughput(_ value: Double?) -> String {
    guard let value, value.isFinite, value >= 0 else { return localized("Awaiting delta") }
    return localizedFormat("%@/s", bytes(UInt64(value)))
}
func duration(_ interval: TimeInterval) -> String {
    let seconds = Int(max(0, interval))
    if seconds < 60 { return localizedFormat("%lds", seconds) }
    if seconds < 3600 { return localizedFormat("%ldm", seconds / 60) }
    return localizedFormat("%ldh %ldm", seconds / 3600, (seconds % 3600) / 60)
}

func collectionStatusMessage(_ status: CollectionStatus?, empty: Bool, volumes: Bool) -> String? {
    switch status {
    case .complete: return empty ? localized(volumes ? "No local volumes observed" : "No network interfaces observed") : nil
    case .partial: return localized(volumes ? "Some volume measurements unavailable" : "Some interface measurements unavailable")
    case .unavailable, nil: return localized(volumes ? "Volume collection unavailable" : "Interface collection unavailable")
    }
}

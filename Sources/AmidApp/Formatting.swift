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
    // ByteCountFormatter writes "1,003 MB" beside "1.28 GB".
    if (1000 << 20..<1 << 30).contains(value) { return localizedFormat("%@ GB", (Double(value) / 1_073_741_824).formatted(.number.precision(.fractionLength(0...2)))) }
    return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory)
}
/// Who can reach a listening port, from the address it is bound to.
func portReach(_ scope: String) -> String {
    switch scope {
    case "Loopback": localized("this Mac only")
    case "All interfaces": localized("your network too")
    default: localized("one network address")
    }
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
/// The same for a narrow column, where a missing reading is a dash.
func shareText(_ raw: Double?, cores: Int) -> String { raw == nil ? "—" : macShare(raw, cores: cores) }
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
/// macOS gives a level, not degrees.
func heatText(_ state: String) -> String {
    switch state {
    case "Nominal": localized("Temperature is normal")
    case "Fair": localized("Slightly warm")
    case "Serious": localized("Hot, so macOS may slow it down")
    case "Critical": localized("Too hot, and macOS is slowing it down")
    default: localized("Temperature not reported")
    }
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

// MARK: Agents
/// Memory with its method where that is not physical footprint (M-04).
func memoryText(_ group: ResourceGroup) -> String {
    bytes(group.memoryBytes) + (group.memoryMethod == .rss ? " RSS" : group.memoryMethod == .mixed ? " mixed" : "")
}
/// "3h 12m": at most two units, never seconds.
func durationText(_ seconds: TimeInterval) -> String {
    guard seconds >= 60 else { return localized("under 1 min") }
    return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2, fractionalPart: .hide(rounded: .down)))
}
func runningTime(since start: Date, now: Date) -> String { durationText(now.timeIntervalSince(start)) }
/// The time alone today, with the day otherwise.
func clockText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    calendar.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month().day().hour().minute())
}
/// "at 6:18 PM" today, "on Dec 31 at 6:18 PM" otherwise.
func momentText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    localizedFormat(calendar.isDate(date, inSameDayAs: now) ? "at %@" : "on %@", clockText(date, now: now, calendar: calendar))
}
/// Distinct ports in order, or nil without any.
func portList(_ endpoints: [Endpoint]) -> String? {
    let ports = Set(endpoints.map(\.port)).sorted()
    return ports.isEmpty ? nil : ports.map(String.init).joined(separator: " · ")
}
func processTitle(_ process: ProcessSample) -> String {
    portList(process.endpoints).map { localizedFormat("%@ on port %@", process.name, $0) } ?? process.name
}
/// "node on port 4000", or "node and 2 more on port 4000 · 5173". A process with a port names the group.
func leftoverTitle(_ leftover: AgentLeftover) -> String {
    guard let first = leftover.processes.first(where: { !$0.endpoints.isEmpty }) ?? leftover.processes.first else { return "" }
    let name = leftover.processes.count == 1 ? first.name : localizedFormat("%@ and %ld more", first.name, leftover.processes.count - 1)
    return portList(leftover.listeners).map { localizedFormat("%@ on port %@", name, $0) } ?? name
}
/// Who started it and when that agent ended, as closely as two samples can say.
func leftoverOrigin(_ leftover: AgentLeftover, project: String?, now: Date = Date()) -> String {
    let tool = leftover.tool.title
    if leftover.endedBy.timeIntervalSince(leftover.lastSeen) < 120 {
        let ended = momentText(leftover.endedBy, now: now)
        return project.map { localizedFormat("Started by %@ in %@, which ended %@.", tool, $0, ended) } ?? localizedFormat("Started by %@, which ended %@.", tool, ended)
    }
    let seen = clockText(leftover.lastSeen, now: now), ended = clockText(leftover.endedBy, now: now)
    return project.map { localizedFormat("Started by %@ in %@, which ended between %@ and %@.", tool, $0, seen, ended) } ?? localizedFormat("Started by %@, which ended between %@ and %@.", tool, seen, ended)
}

/// "node on port 4000 was left running by an agent that ended at 9:52 PM. It uses 412 MB."
func leftRunningText(_ leftovers: [AgentLeftover], now: Date = Date()) -> String? {
    guard let first = leftovers.first else { return nil }
    if leftovers.count > 1 { return localizedFormat("Left running by %ld agents", leftovers.count) }
    let title = leftoverTitle(first), memory = memoryText(first.usage)
    return first.endedBy.timeIntervalSince(first.lastSeen) < 120
        ? localizedFormat("%@ was left running by an agent that ended %@. It uses %@.", title, momentText(first.endedBy, now: now), memory)
        : localizedFormat("%@ was left running by an agent that has ended. It uses %@.", title, memory)
}

// MARK: Keep awake
@MainActor func awakeText(_ keepAwake: KeepAwakeController) -> String {
    guard keepAwake.session != nil else { return localized("Keep awake") }
    guard let end = keepAwake.endsAt else { return localized("Awake until you turn it off") }
    return localizedFormat("Awake until %@", end.formatted(date: .omitted, time: .shortened))
}
/// What keep awake cannot do, and what ends every session early.
func keepAwakeLimits(hasBattery: Bool, floor: Int, display: Bool) -> String {
    let screen = display ? localized("While the display stays on, this Mac may not lock by itself.") : localized("The display can still turn off.")
    let ends = hasBattery ? localizedFormat("It ends if you choose Sleep or restart, if closing the lid puts this Mac to sleep, at %ld%% battery, or if this Mac gets too hot.", floor)
        : localized("It ends if you choose Sleep or restart, or if this Mac gets too hot.")
    return screen + " " + ends
}
func keepAwakeNote(lastEnd: KeepAwakeEnd?, interrupted: Bool) -> String? {
    switch lastEnd {
    case .lowBattery(let percent): localizedFormat("Keep awake stopped at %ld%% battery.", percent)
    case .heat: localized("Keep awake stopped because this Mac got too hot.")
    case .noPowerReading: localized("Keep awake stopped because macOS gave no battery reading.")
    case .refused: localized("macOS refused to keep this Mac awake.")
    case .slept: localized("Keep awake ended when this Mac went to sleep.")
    case .timeReached, .stopped, nil: interrupted ? localized("macOS dropped keep awake for a while, so this Mac may have slept.") : nil
    }
}

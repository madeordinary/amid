@testable import AmidCore

extension MetricAggregate {
    /// Readings that each cover the same time, for fixtures where only the values matter.
    mutating func add(_ value: Double?) { add(value, seconds: 1, held: Double(count)) }
}

import Foundation

/// CPU used by processes that ended between two samples, credited to the process that started them. When a parent collects an
/// ended child, macOS adds the child's whole CPU total, and what that child had collected itself, to the parent. Whatever
/// samples already showed while a process ran is taken off again, so nothing counts twice; anything uncertain is left out.
struct FinishedChildren {
    struct Ended {
        let parent: Int32
        /// Its own and its collected CPU at the last reading, in nanoseconds; nil when it could never be read.
        let counted: UInt64?
    }
    private var counted: [Int32: UInt64] = [:], unknown = Set<Int32>()

    init(ended: [Int32: Ended]) {
        for process in ended.values {
            // Its CPU went up through any parents that ended too, to the first one still running.
            var receiver = process.parent, steps = 0
            while let next = ended[receiver], steps < ended.count { receiver = next.parent; steps += 1 }
            if let value = process.counted { counted[receiver, default: 0] &+= value } else { unknown.insert(receiver) }
        }
    }
    /// What samples already showed of the children `pid` collected; nil when one of them could not be read.
    func alreadyCounted(_ pid: Int32) -> UInt64? { unknown.contains(pid) ? nil : counted[pid] ?? 0 }
    /// New CPU for `pid`, whose collected total rose by `grown`. More than every core could have done is a miscount.
    func credit(_ pid: Int32, grown: UInt64, limit: UInt64) -> UInt64 {
        guard let seen = alreadyCounted(pid), grown > seen, grown - seen <= limit else { return 0 }
        return grown - seen
    }
}

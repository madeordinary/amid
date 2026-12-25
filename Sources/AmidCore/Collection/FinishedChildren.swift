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
    private let ended: [Int32: Ended]
    private var counted: [Int32: UInt64] = [:], unknown = Set<Int32>()

    init(ended: [Int32: Ended]) {
        self.ended = ended
        for process in ended.values {
            let receiver = receiver(process.parent)
            if let value = process.counted { counted[receiver, default: 0] &+= value } else { unknown.insert(receiver) }
        }
    }
    /// CPU goes up through any parents that ended too, to the first one still listed.
    private func receiver(_ parent: Int32) -> Int32 {
        var receiver = parent, steps = 0
        while let next = ended[receiver], steps < ended.count { receiver = next.parent; steps += 1 }
        return receiver
    }
    /// What samples already showed of the children `pid` collected; nil when one of them could not be read.
    func alreadyCounted(_ pid: Int32) -> UInt64? { unknown.contains(pid) ? nil : counted[pid] ?? 0 }
    /// New CPU for `pid`, whose collected total rose by `grown`. More than every core could have done is a miscount.
    func credit(_ pid: Int32, grown: UInt64, limit: UInt64) -> UInt64 {
        guard let seen = alreadyCounted(pid), grown > seen, grown - seen <= limit else { return 0 }
        return grown - seen
    }

    /// Settles every listed process's account for one interval and returns the CPU to add, by process ID. `hasGone` says
    /// whether a process read in this sample has since been collected.
    static func settle<Account: ChildCPUAccount>(_ accounts: [Int32: Account], ended: [Int32: Ended], limit: UInt64, hasGone: (Int32, Account) -> Bool) -> [Int32: UInt64] {
        let grown = Set(accounts.lazy.filter { !$0.value.zombie && $0.value.childrenRead > $0.value.children }.map(\.key))
        guard !grown.isEmpty || !ended.isEmpty else { return [:] }
        let finished = FinishedChildren(ended: ended)
        var early = Set<Int32>()
        for (pid, account) in accounts {
            // An ended process passes on what it had collected only when its own parent collects it, perhaps samples later.
            if account.zombie {
                if let seen = finished.alreadyCounted(pid) { account.children &+= seen } else { account.childrenUnknown = true }
            }
            // A process read a moment before it was collected is in both readings. The next sample, without it, sorts that out.
            let receiver = finished.receiver(account.parent)
            if grown.contains(receiver) || receiver != account.parent, hasGone(pid, account) {
                if grown.contains(receiver) { early.insert(receiver) }
                account.parent = receiver
            }
        }
        var credit: [Int32: UInt64] = [:]
        for pid in grown {
            guard let account = accounts[pid] else { continue }
            let growth = account.childrenRead - account.children
            if early.contains(pid), !account.ignoresChildren, let seen = finished.alreadyCounted(pid) { account.children += min(seen, growth); continue }
            if !account.ignoresChildren, !early.contains(pid) { credit[pid] = finished.credit(pid, grown: growth, limit: limit) }
            account.children = account.childrenRead
        }
        return credit
    }
    /// Starts every account afresh after an interval that could not be settled, so its CPU is left out instead of shown late.
    static func restart<Account: ChildCPUAccount>(_ accounts: [Int32: Account]) {
        for account in accounts.values { if account.zombie { account.childrenUnknown = true } else { account.children = account.childrenRead } }
    }
}

/// What is known of the CPU of a listed process's ended children.
protocol ChildCPUAccount: AnyObject {
    var parent: Int32 { get set }
    /// As last settled, and as just read.
    var children: UInt64 { get set }
    var childrenRead: UInt64 { get }
    /// It collected a child whose CPU was never readable, so its own total can't be split any more.
    var childrenUnknown: Bool { get set }
    /// macOS counts the children of a process that ignores their exits twice.
    var ignoresChildren: Bool { get }
    /// Ended, and waiting for its parent to collect it.
    var zombie: Bool { get }
}
extension ChildCPUAccount {
    func ended(ownCPU: UInt64?) -> FinishedChildren.Ended {
        .init(parent: parent, counted: ignoresChildren || childrenUnknown ? nil : ownCPU.map { $0 &+ children })
    }
}

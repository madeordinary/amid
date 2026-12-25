import Foundation
import CAmid

/// A process identity without the boot ID, which is constant for a sampler's lifetime. Hashing four integers instead of
/// a 36-character string keeps the per-process dictionaries cheap; keys never outlive a boot because the app restarts.
struct ProcessKey: Hashable, Sendable {
    let pid: Int32, uid: UInt32, seconds: UInt64, micros: UInt64
    init(_ identity: ProcessIdentity) { pid = identity.pid; uid = identity.uid; seconds = identity.startSeconds; micros = identity.startMicroseconds }
    init(_ row: AmidRow) { pid = row.pid; uid = row.uid; seconds = row.seconds; micros = row.micros }
}

/// The kernel's process list, read into buffers kept between samples: allocating them each time costs more than the read.
/// Used only by the sampler actor that owns it.
final class ProcessTable {
    private var capacity = 1024
    var failsOnceForTesting = false
    private var scratch: UnsafeMutableRawPointer?
    private var rows: UnsafeMutablePointer<AmidRow>?
    deinit { scratch?.deallocate(); rows?.deallocate() }
    /// Valid until the next read. Nil when macOS gives no list, or an implausibly long one.
    func read() -> UnsafeBufferPointer<AmidRow>? {
        if failsOnceForTesting { failsOnceForTesting = false; return nil }
        while capacity <= 65536 {
            if scratch == nil {
                scratch = .allocate(byteCount: capacity * amid_table_row(), alignment: 16); rows = .allocate(capacity: capacity)
            }
            let count = amid_table(scratch, capacity * amid_table_row(), rows, Int32(capacity))
            if count >= 0 { return UnsafeBufferPointer(start: rows, count: Int(count)) }
            guard count == -2 else { return nil }
            scratch?.deallocate(); rows?.deallocate(); scratch = nil; rows = nil; capacity *= 2
        }
        return nil
    }
}

/// UTF-8 byte identity (not canonical String equality). Contiguous storage is compared by pointer, then memcmp.
func sameBytes(_ a: String, _ b: String) -> Bool {
    let contiguous = a.utf8.withContiguousStorageIfAvailable { x in
        b.utf8.withContiguousStorageIfAvailable { y in
            x.count == y.count && (x.count == 0 || x.baseAddress == y.baseAddress || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0)
        }
    }
    if let contiguous, let result = contiguous { return result }
    return a.utf8.elementsEqual(b.utf8)
}

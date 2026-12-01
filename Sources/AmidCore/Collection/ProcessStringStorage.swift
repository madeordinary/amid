import Foundation

/// A process identity without the boot ID, which is constant for a sampler's lifetime. Hashing four integers instead of
/// a 36-character string keeps the per-process dictionaries cheap; keys never outlive a boot because the app restarts.
struct ProcessKey: Hashable, Sendable {
    let pid: Int32, uid: UInt32, seconds: UInt64, micros: UInt64
    init(_ identity: ProcessIdentity) { pid = identity.pid; uid = identity.uid; seconds = identity.startSeconds; micros = identity.startMicroseconds }
}

/// Shares storage only after current values have been freshly collected and validated.
/// Retains strings from one accepted sample, never cached measurements or process samples.
struct ProcessStringStorage: Sendable {
    private struct Fields: Sendable {
        var executable: String
        var name: String
        var runtime: String?
        var workingDirectory: String?
        var projectPath: String?
        var applicationID: String
        var applicationName: String
        var groupingReason: String
        var endpointAddresses: [String]
        init(_ sample: ProcessSample) {
            executable = sample.executable; name = sample.name; runtime = sample.runtime
            workingDirectory = sample.workingDirectory; projectPath = sample.projectPath
            applicationID = sample.applicationID; applicationName = sample.applicationName
            groupingReason = sample.groupingReason; endpointAddresses = sample.endpoints.map(\.address)
        }
    }
    private var previous: [ProcessKey: Fields] = [:]
    var retainedIdentityCount: Int { previous.count }
    mutating func reset() { previous.removeAll() }
    mutating func reuseStorage(in samples: inout [ProcessSample]) {
        var next: [ProcessKey: Fields] = [:]
        next.reserveCapacity(samples.count)
        for index in samples.indices {
            let key = ProcessKey(samples[index].identity)
            if let old = previous[key] {
                samples[index].executable = equalStorage(samples[index].executable, old.executable)
                samples[index].name = equalStorage(samples[index].name, old.name)
                samples[index].runtime = equalStorage(samples[index].runtime, old.runtime)
                samples[index].workingDirectory = equalStorage(samples[index].workingDirectory, old.workingDirectory)
                samples[index].projectPath = equalStorage(samples[index].projectPath, old.projectPath)
                samples[index].applicationID = equalStorage(samples[index].applicationID, old.applicationID)
                samples[index].applicationName = equalStorage(samples[index].applicationName, old.applicationName)
                samples[index].groupingReason = equalStorage(samples[index].groupingReason, old.groupingReason)
                for endpoint in samples[index].endpoints.indices where old.endpointAddresses.indices.contains(endpoint) {
                    samples[index].endpoints[endpoint].address = equalStorage(samples[index].endpoints[endpoint].address, old.endpointAddresses[endpoint])
                }
            }
            next[key] = Fields(samples[index])
        }
        previous = next
    }
    private func equalStorage(_ fresh: String, _ old: String) -> String { Self.sameBytes(fresh, old) ? old : fresh }
    /// UTF-8 byte identity (not canonical String equality). Contiguous storage is compared by pointer, then memcmp.
    static func sameBytes(_ a: String, _ b: String) -> Bool {
        let contiguous = a.utf8.withContiguousStorageIfAvailable { x in
            b.utf8.withContiguousStorageIfAvailable { y in
                x.count == y.count && (x.count == 0 || x.baseAddress == y.baseAddress || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0)
            }
        }
        if let contiguous, let result = contiguous { return result }
        return a.utf8.elementsEqual(b.utf8)
    }
    private func equalStorage(_ fresh: String?, _ old: String?) -> String? {
        guard let freshValue = fresh, let oldValue = old else { return fresh }
        return equalStorage(freshValue, oldValue)
    }
}

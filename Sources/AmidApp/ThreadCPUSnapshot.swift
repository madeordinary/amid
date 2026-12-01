import Foundation
import Darwin

/// Verification-only CPU counters for this process's own threads: kernel thread ids, user+system
/// times, pthread names, and the label of the dispatch queue a thread is draining at the snapshot
/// instant. Never other processes, stacks or payloads.
struct ThreadCPUSnapshot: Sendable, Equatable {
    struct Thread: Sendable, Equatable {
        var id: UInt64
        var name: String
        var queueLabel: String?
        var cpuNanoseconds: UInt64
    }
    var threads: [Thread]
    /// Live plus terminated threads (task_info). Nil when unavailable.
    var processCPUNanoseconds: UInt64?
    var terminatedThreadsCPUNanoseconds: UInt64?
    /// CPU the calling thread spent taking this snapshot; it is inside that thread's own delta.
    var captureCPUNanoseconds: UInt64 = 0
    /// Process-wide performance-level split from proc_pid_rusage(RUSAGE_INFO_V6). Nil when unavailable.
    var counters: ProcessCounters?

    struct ProcessCounters: Sendable, Equatable {
        var cpuNanoseconds: UInt64
        var pCoreCPUNanoseconds: UInt64
        var instructions: UInt64
        var cycles: UInt64
        var pCoreInstructions: UInt64
        var pCoreCycles: UInt64
    }

    /// Call on the main thread; elsewhere returns nil.
    static func currentMainThreadID() -> UInt64? {
        guard pthread_main_np() != 0 else { return nil }
        var id: UInt64 = 0
        return pthread_threadid_np(nil, &id) == 0 ? id : nil
    }

    /// The calling thread's own id and the label of the dispatch queue it is draining right now (self-reported).
    static func currentThreadQueue() -> (id: UInt64, label: String)? {
        var id: UInt64 = 0
        guard pthread_threadid_np(nil, &id) == 0 else { return nil }
        return (id, String(cString: __dispatch_queue_get_label(nil)))
    }

    /// rusage times are Mach ticks on Apple silicon; convert with mach_timebase_info.
    static func processCounters() -> ProcessCounters? {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
        }
        var timebase = mach_timebase_info_data_t()
        guard status == 0, mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else { return nil }
        func nanoseconds(_ ticks: UInt64) -> UInt64 { UInt64(Double(ticks) * Double(timebase.numer) / Double(timebase.denom)) }
        return ProcessCounters(cpuNanoseconds: nanoseconds(info.ri_user_time &+ info.ri_system_time),
                               pCoreCPUNanoseconds: nanoseconds(info.ri_user_ptime &+ info.ri_system_ptime),
                               instructions: info.ri_instructions, cycles: info.ri_cycles,
                               pCoreInstructions: info.ri_pinstructions, pCoreCycles: info.ri_pcycles)
    }

    static func capture() -> ThreadCPUSnapshot? {
        let costStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let task = mach_task_self_
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(task, &list, &count) == KERN_SUCCESS, let list else { return nil }
        // task_threads returns one send right per thread plus an out-of-line array in our address space.
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(task, list[index]) }
            vm_deallocate(task, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var threads: [Thread] = []
        threads.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            if let thread = read(list[index]) { threads.append(thread) }
        }
        let process = processTimes()
        let counters = processCounters()
        let costEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        return ThreadCPUSnapshot(threads: threads, processCPUNanoseconds: process?.total,
                                 terminatedThreadsCPUNanoseconds: process?.terminated,
                                 captureCPUNanoseconds: costEnd >= costStart ? costEnd - costStart : 0, counters: counters)
    }

    /// A thread that exits after task_threads fails thread_info and is skipped.
    private static func read(_ port: thread_act_t) -> Thread? {
        guard let extended = threadInfo(port, THREAD_EXTENDED_INFO, thread_extended_info_data_t()),
              let identifier = threadInfo(port, THREAD_IDENTIFIER_INFO, thread_identifier_info_data_t()) else { return nil }
        let name = withUnsafeBytes(of: extended.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let (cpu, overflow) = extended.pth_user_time.addingReportingOverflow(extended.pth_system_time)
        guard !overflow else { return nil }
        return Thread(id: identifier.thread_id, name: name, queueLabel: queueLabel(slot: identifier.dispatch_qaddr), cpuNanoseconds: cpu)
    }

    private static func threadInfo<Info>(_ port: thread_act_t, _ flavor: Int32, _ initial: Info) -> Info? {
        var value = initial
        let expected = MemoryLayout<Info>.size / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(expected)
        let status = withUnsafeMutablePointer(to: &value) {
            $0.withMemoryRebound(to: integer_t.self, capacity: expected) { thread_info(port, thread_flavor_t(flavor), $0, &count) }
        }
        return status == KERN_SUCCESS && Int(count) == expected ? value : nil
    }

    private static func processTimes() -> (total: UInt64, terminated: UInt64)? {
        func taskInfo<Info>(_ flavor: Int32, _ initial: Info) -> Info? {
            var value = initial
            let expected = MemoryLayout<Info>.size / MemoryLayout<natural_t>.size
            var count = mach_msg_type_number_t(expected)
            let status = withUnsafeMutablePointer(to: &value) {
                $0.withMemoryRebound(to: integer_t.self, capacity: expected) { task_info(mach_task_self_, task_flavor_t(flavor), $0, &count) }
            }
            return status == KERN_SUCCESS && Int(count) == expected ? value : nil
        }
        func nanoseconds(_ time: time_value_t) -> UInt64? {
            guard time.seconds >= 0, time.microseconds >= 0 else { return nil }
            return UInt64(time.seconds) * 1_000_000_000 + UInt64(time.microseconds) * 1_000
        }
        // Terminated first, then live: a thread exiting between the reads is missed, never counted twice.
        guard let basic = taskInfo(MACH_TASK_BASIC_INFO, mach_task_basic_info_data_t()),
              let live = taskInfo(TASK_THREAD_TIMES_INFO, task_thread_times_info_data_t()),
              let terminatedUser = nanoseconds(basic.user_time), let terminatedSystem = nanoseconds(basic.system_time),
              let liveUser = nanoseconds(live.user_time), let liveSystem = nanoseconds(live.system_time) else { return nil }
        let terminated = terminatedUser + terminatedSystem
        return (terminated + liveUser + liveSystem, terminated)
    }

    /// libdispatch's exported debugger offsets give the label field of a queue object.
    private static let labelOffset: UInt64? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "dispatch_queue_offsets") else { return nil } // bitPattern -2 is RTLD_DEFAULT
        let fields = symbol.assumingMemoryBound(to: UInt16.self) // dqo_version, dqo_label, dqo_label_size
        return fields[0] >= 1 && fields[2] == 8 ? UInt64(fields[1]) : nil
    }()

    /// Every read goes through vm_read_overwrite, so a queue or thread released concurrently yields nil, never a fault.
    private static func queueLabel(slot: UInt64) -> String? {
        guard let labelOffset, let queue = readWord(slot), queue != 0,
              let label = readWord(queue &+ labelOffset), label != 0 else { return nil }
        let page = UInt64(getpagesize())
        let length = Int(min(64, page - label % page))
        var buffer = [UInt8](repeating: 0, count: length)
        var copied: vm_size_t = 0
        let status = buffer.withUnsafeMutableBytes {
            vm_read_overwrite(mach_task_self_, vm_address_t(label), vm_size_t(length), vm_address_t(UInt(bitPattern: $0.baseAddress)), &copied)
        }
        guard status == KERN_SUCCESS else { return nil }
        let bytes = buffer.prefix(Int(copied)).prefix { $0 != 0 }
        guard !bytes.isEmpty, bytes.allSatisfy({ (0x20..<0x7f).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func readWord(_ address: UInt64) -> UInt64? {
        guard address != 0 else { return nil }
        var value: UInt64 = 0
        var copied: vm_size_t = 0
        let status = withUnsafeMutablePointer(to: &value) {
            vm_read_overwrite(mach_task_self_, vm_address_t(address), vm_size_t(8), vm_address_t(UInt(bitPattern: $0)), &copied)
        }
        return status == KERN_SUCCESS && copied == 8 ? value : nil
    }
}

/// Accumulates per-thread CPU across snapshots of this process. Kernel thread ids are unique per boot,
/// so a thread first seen after the begin snapshot was created during the run and counts from zero.
struct ThreadCPUProfile {
    enum ThreadClass: String, Codable, CaseIterable {
        case main, cooperativePool, otherNamed, otherDispatchQueue, unnamedNoQueueObserved
    }
    struct ClassReport: Codable, Equatable {
        var threads = 0
        var survivingThreads = 0
        var cpuSeconds = 0.0
        var exitedThreadsCPUSeconds = 0.0
        var millisecondsPerSample: Double?
        var names: [String] = []
        var queueLabels: [String] = []
    }
    struct ThreadReport: Codable, Equatable {
        var threadClass: ThreadClass
        var name: String
        var queueLabels: [String]
        var cpuSeconds: Double
        var millisecondsPerSample: Double?
        var presentAtBegin: Bool
        var survived: Bool
    }
    struct Report: Codable, Equatable {
        var samples: Int
        var snapshots: Int
        var snapshotCPUSeconds: Double
        var mainThreadIdentified: Bool
        var processCPUSeconds: Double?
        var processMillisecondsPerSample: Double?
        var terminatedThreadsCPUSeconds: Double?
        var survivingThreadsCPUSeconds: Double
        var exitedDuringRunCPUSeconds: Double?
        var exitedDuringRunMillisecondsPerSample: Double?
        var unobservedCPUSeconds: Double?
        var unobservedMillisecondsPerSample: Double?
        var threadsAtBegin: Int
        var threadsAtFinish: Int
        var distinctThreadsObserved: Int
        var classes: [String: ClassReport]
        var topThreads: [ThreadReport]
        var queueProbes: Int
        var performanceLevels: PerformanceLevelReport?
        var notes: [String]
    }
    /// Whole-process split by core type; instructions do not depend on clock frequency or core type.
    struct PerformanceLevelReport: Codable, Equatable {
        var cpuMillisecondsPerSample: Double
        var pCoreMillisecondsPerSample: Double
        var eCoreMillisecondsPerSample: Double
        var instructionsPerSample: Double
        var cyclesPerSample: Double
        var pCoreInstructionShare: Double?
        var cyclesPerInstruction: Double?
    }
    private struct Record {
        var baseline: UInt64
        var latest: UInt64
        var name: String
        var labels: Set<String>
        var presentAtBegin: Bool
        var regressed = false
    }
    let mainThreadID: UInt64?
    private let begin: ThreadCPUSnapshot
    private var records: [UInt64: Record] = [:]
    private var snapshots = 1
    private var queueProbes = 0
    private var captureNanoseconds: UInt64

    init(mainThreadID: UInt64?, begin: ThreadCPUSnapshot) {
        self.mainThreadID = mainThreadID; self.begin = begin
        captureNanoseconds = begin.captureCPUNanoseconds
        for thread in begin.threads {
            records[thread.id] = Record(baseline: thread.cpuNanoseconds, latest: thread.cpuNanoseconds, name: thread.name,
                                        labels: Set([thread.queueLabel].compactMap { $0 }), presentAtBegin: true)
        }
    }

    mutating func observe(_ snapshot: ThreadCPUSnapshot) {
        snapshots += 1; captureNanoseconds += snapshot.captureCPUNanoseconds
        for thread in snapshot.threads {
            var record = records[thread.id] ?? Record(baseline: 0, latest: 0, name: "", labels: [], presentAtBegin: false)
            if thread.cpuNanoseconds >= record.latest { record.latest = thread.cpuNanoseconds } else { record.regressed = true }
            if !thread.name.isEmpty { record.name = thread.name }
            if let label = thread.queueLabel { record.labels.insert(label) }
            records[thread.id] = record
        }
    }

    /// A label a thread reported for itself while running a probe job after the begin snapshot.
    /// An unseen id was created after begin, so its baseline is zero.
    mutating func recordQueueProbe(threadID: UInt64, label: String) {
        queueProbes += 1
        var record = records[threadID] ?? Record(baseline: 0, latest: 0, name: "", labels: [], presentAtBegin: false)
        record.labels.insert(label)
        records[threadID] = record
    }

    func classify(id: UInt64, name: String, labels: Set<String>) -> ThreadClass {
        if id == mainThreadID { return .main }
        if name.contains("com.apple.root") || name.contains("cooperative") || labels.contains(where: { $0.contains("cooperative") }) { return .cooperativePool }
        if !name.isEmpty { return .otherNamed }
        return labels.isEmpty ? .unnamedNoQueueObserved : .otherDispatchQueue
    }

    func report(finish: ThreadCPUSnapshot, samples: Int) -> Report {
        var finished = self
        finished.observe(finish)
        func seconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1e9 }
        func perSample(_ seconds: Double?) -> Double? { samples > 0 ? seconds.map { $0 * 1000 / Double(samples) } : nil }
        let survivors = Set(finish.threads.map(\.id))
        var classes = Dictionary(uniqueKeysWithValues: ThreadClass.allCases.map { ($0, ClassReport()) })
        var threads: [ThreadReport] = []
        var survivingNanoseconds: UInt64 = 0, observedNanoseconds: UInt64 = 0
        var names: [ThreadClass: Set<String>] = [:], labels: [ThreadClass: Set<String>] = [:]
        for (id, record) in finished.records {
            let delta = record.regressed || record.latest < record.baseline ? 0 : record.latest - record.baseline
            let survived = survivors.contains(id)
            let threadClass = classify(id: id, name: record.name, labels: record.labels)
            observedNanoseconds += delta
            if survived { survivingNanoseconds += delta }
            classes[threadClass]?.threads += 1
            classes[threadClass]?.cpuSeconds += seconds(delta)
            if survived { classes[threadClass]?.survivingThreads += 1 } else { classes[threadClass]?.exitedThreadsCPUSeconds += seconds(delta) }
            if !record.name.isEmpty { names[threadClass, default: []].insert(record.name) }
            labels[threadClass, default: []].formUnion(record.labels)
            threads.append(ThreadReport(threadClass: threadClass, name: record.name, queueLabels: record.labels.sorted(),
                                        cpuSeconds: seconds(delta), millisecondsPerSample: perSample(seconds(delta)),
                                        presentAtBegin: record.presentAtBegin, survived: survived))
        }
        for threadClass in ThreadClass.allCases {
            guard var value = classes[threadClass] else { continue }
            value.millisecondsPerSample = perSample(value.cpuSeconds)
            value.names = (names[threadClass] ?? []).sorted()
            value.queueLabels = (labels[threadClass] ?? []).sorted()
            classes[threadClass] = value
        }
        let process: Double? = begin.processCPUNanoseconds.flatMap { before in
            finish.processCPUNanoseconds.flatMap { $0 >= before ? seconds($0 - before) : nil }
        }
        let terminated: Double? = begin.terminatedThreadsCPUNanoseconds.flatMap { before in
            finish.terminatedThreadsCPUNanoseconds.flatMap { $0 >= before ? seconds($0 - before) : nil }
        }
        let exited = process.map { $0 - seconds(survivingNanoseconds) }
        let unobserved = process.map { $0 - seconds(observedNanoseconds) }
        threads.sort { $0.cpuSeconds > $1.cpuSeconds }
        var levels: PerformanceLevelReport?
        if let before = begin.counters, let after = finish.counters, samples > 0,
           after.cpuNanoseconds >= before.cpuNanoseconds, after.pCoreCPUNanoseconds >= before.pCoreCPUNanoseconds,
           after.instructions >= before.instructions, after.cycles >= before.cycles,
           after.pCoreInstructions >= before.pCoreInstructions, after.pCoreCycles >= before.pCoreCycles {
            let count = Double(samples)
            let cpu = seconds(after.cpuNanoseconds - before.cpuNanoseconds), pCore = seconds(after.pCoreCPUNanoseconds - before.pCoreCPUNanoseconds)
            let instructions = Double(after.instructions - before.instructions), cycles = Double(after.cycles - before.cycles)
            levels = PerformanceLevelReport(cpuMillisecondsPerSample: cpu * 1000 / count, pCoreMillisecondsPerSample: pCore * 1000 / count,
                                            eCoreMillisecondsPerSample: max(0, cpu - pCore) * 1000 / count,
                                            instructionsPerSample: instructions / count, cyclesPerSample: cycles / count,
                                            pCoreInstructionShare: instructions > 0 ? Double(after.pCoreInstructions - before.pCoreInstructions) / instructions : nil,
                                            cyclesPerInstruction: instructions > 0 ? cycles / instructions : nil)
        }
        return Report(samples: samples, snapshots: finished.snapshots, snapshotCPUSeconds: seconds(finished.captureNanoseconds),
                      mainThreadIdentified: mainThreadID.map { id in finished.records[id] != nil } ?? false,
                      processCPUSeconds: process, processMillisecondsPerSample: perSample(process),
                      terminatedThreadsCPUSeconds: terminated,
                      survivingThreadsCPUSeconds: seconds(survivingNanoseconds),
                      exitedDuringRunCPUSeconds: exited, exitedDuringRunMillisecondsPerSample: perSample(exited),
                      unobservedCPUSeconds: unobserved, unobservedMillisecondsPerSample: perSample(unobserved),
                      threadsAtBegin: begin.threads.count, threadsAtFinish: finish.threads.count,
                      distinctThreadsObserved: finished.records.count,
                      classes: Dictionary(uniqueKeysWithValues: classes.map { ($0.key.rawValue, $0.value) }),
                      topThreads: Array(threads.prefix(16)),
                      queueProbes: finished.queueProbes, performanceLevels: levels,
                      notes: [
                        "Verification-only counters for this process's own threads: task_threads + thread_info THREAD_EXTENDED_INFO (user+system) and THREAD_IDENTIFIER_INFO ids. Process CPU is task_info terminated + live thread times. No other process, stack or payload is read.",
                        "Snapshots are taken at measurement begin, after each accepted sample's observation on the main thread, and at finish. Per-thread CPU is latest observed minus begin value (zero for threads created during the run).",
                        "Swift cooperative pool threads are unnamed; they are classified by a dispatch queue label containing 'cooperative', seen either at a snapshot instant or self-reported by a tiny utility-priority Task.detached probe launched after each sample (queueProbes). Workqueue threads can serve different queues over their lifetime, so a label means the thread served that queue at least once. Workers never seen draining a queue land in unnamedNoQueueObserved.",
                        "performanceLevels is whole-process proc_pid_rusage(RUSAGE_INFO_V6): Mach-tick times converted with mach_timebase_info; E-core = total minus P-core time; instructions and cycles are retired-instruction and cycle counters.",
                        "exitedDuringRun = process delta minus surviving-thread deltas. It includes exited threads' CPU seen at intermediate snapshots (exitedThreadsCPUSeconds per class) plus unobserved CPU. unobserved = process delta minus every observed thread delta: threads that lived and died between snapshots, exiting threads' tails after their last snapshot, and read skew (can be slightly negative).",
                        "snapshotCPUSeconds is the calling (main) thread's own CPU for taking snapshots and is included in the main class.",
                        "Thread times have microsecond resolution."
                      ])
    }
}

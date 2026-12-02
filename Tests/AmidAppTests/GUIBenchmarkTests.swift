import XCTest
@testable import AmidApp

final class GUIBenchmarkTests: XCTestCase {
    private func warmedRun(seconds: Double = 30) -> GUIBenchmarkEvidence {
        var run = GUIBenchmarkEvidence(requestedSeconds: seconds)
        for _ in 0..<2 { run.observe(available: true, elapsed: 0, cadence: 5, processCount: 10) }
        run.begin(active: true)
        return run
    }
    func testSilentLaunchAndSuspendedWarmupCannotPass() {
        var run = GUIBenchmarkEvidence(requestedSeconds: 30)
        run.begin(active: true)
        XCTAssertEqual(run.phase, .invalid)
        var suspended = warmedRun()
        suspended.invalidate("screen lock")
        suspended.observe(available: true, elapsed: 5, cadence: 5, processCount: 10)
        suspended.finish(elapsed: 30, active: true)
        XCTAssertEqual(suspended.phase, .invalid)
        XCTAssertEqual(suspended.acceptedSamples, 0)
    }
    func testContinuousSamplingAndTailGap() {
        var run = warmedRun()
        for time in stride(from: 5.0, through: 30, by: 5) {
            run.observe(available: true, elapsed: time, cadence: 5, processCount: 10)
        }
        run.finish(elapsed: 30, active: true)
        XCTAssertEqual(run.phase, .completed)
        XCTAssertEqual(run.acceptedSamples, 6)
        XCTAssertEqual(run.maximumGapSeconds, 5)
        var gap = warmedRun()
        gap.observe(available: true, elapsed: 5, cadence: 5, processCount: 10)
        gap.observe(available: true, elapsed: 10, cadence: 5, processCount: 10)
        gap.finish(elapsed: 30, active: true)
        XCTAssertEqual(gap.phase, .invalid)
    }
    func testUnavailableSampleAndLongSuspensionStayInvalid() {
        var run = warmedRun()
        run.observe(available: false, elapsed: 5, cadence: 5, processCount: 0)
        XCTAssertEqual(run.unavailableSamples, 1)
        run.finish(elapsed: 30, active: true)
        XCTAssertEqual(run.phase, .invalid)
        var gap = warmedRun()
        gap.observe(available: true, elapsed: 90, cadence: 5, processCount: 10)
        gap.finish(elapsed: 90, active: true)
        XCTAssertEqual(gap.phase, .invalid)
    }
    func testTailGapUsesLatestCadenceAfterPolicyChanges() {
        var run = warmedRun(seconds: 50)
        run.observe(available: true, elapsed: 5, cadence: 10, processCount: 10)
        run.observe(available: true, elapsed: 15, cadence: 5, processCount: 10)
        run.observe(available: true, elapsed: 30, cadence: 5, processCount: 10)
        run.finish(elapsed: 50, active: true)
        XCTAssertEqual(run.phase, .invalid)
    }
    @MainActor
    func testThreadProfileIsOmittedUnlessRequested() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-benchmark-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("result.json")
        // The initializer's default: xctest is not launched with --profile-threads.
        let run = GUIBenchmarkSession(seconds: 0, output: output, retention: "week")
        for _ in 0..<2 { run.observe(available: true, cadence: 5, processCount: 10) }
        run.begin(active: true)
        for _ in 0..<2 { run.observe(available: true, cadence: 5, processCount: 10) }
        run.finish(active: true)
        let artifact = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
        XCTAssertNil(artifact["threadCPU"], "Ordinary benchmark runs carry no per-thread profiling cost or output.")
        XCTAssertNotNil(artifact["measurement"])
    }
    @MainActor
    func testCompletedArtifactIsFrozenAcrossQuitAndRepeatedFinish() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amid-benchmark-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("result.json")
        let run = GUIBenchmarkSession(seconds: 0, output: output, retention: "week", profileThreads: true)
        for _ in 0..<2 { run.observe(available: true, cadence: 5, processCount: 10) }
        run.begin(active: true)
        for _ in 0..<2 { run.observe(available: true, cadence: 5, processCount: 10) }
        run.finish(active: true)
        XCTAssertEqual(run.evidence.phase, .completed)
        let original = try Data(contentsOf: output)
        let status = try Data(contentsOf: output.appendingPathExtension("status.json"))
        run.invalidate("quit"); run.finish(active: false)
        run.invalidate("cancelled"); run.finish(active: false)
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathExtension("status.json")), status)
        XCTAssertEqual(run.evidence.phase, .completed)
        let artifact = try JSONSerialization.jsonObject(with: original) as? [String: Any]
        let threadCPU = try XCTUnwrap(artifact?["threadCPU"] as? [String: Any])
        XCTAssertEqual(threadCPU["mainThreadIdentified"] as? Bool, true)
        XCTAssertNotNil(threadCPU["processCPUSeconds"] as? Double)
    }

    private func burnCPU(milliseconds: Double) {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var value: UInt64 = 1
        while Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) < milliseconds * 1_000_000 {
            for index in 0..<10_000 { value = value &* 6364136223846793005 &+ UInt64(index) }
        }
        XCTAssertNotEqual(value, 0)
    }
    /// Nonisolated so the C entry closure is not inferred @MainActor (its isolation check would trap off-main).
    /// Burns ~40 ms of CPU on a new pthread, joins it and returns its kernel thread id.
    nonisolated private static func runExitingThread() -> UInt64? {
        let threadID = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        defer { threadID.deallocate() }
        threadID.pointee = 0
        var thread: pthread_t?
        guard pthread_create(&thread, nil, { context in
            var id: UInt64 = 0; pthread_threadid_np(nil, &id)
            context.assumingMemoryBound(to: UInt64.self).pointee = id
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var value: UInt64 = 1
            while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start < 40_000_000 { value = value &* 31 &+ 7 }
            return value == 0 ? context : nil
        }, threadID) == 0, let thread, pthread_join(thread, nil) == 0, threadID.pointee != 0 else { return nil }
        return threadID.pointee
    }
    @MainActor
    func testThreadSnapshotFindsMainThreadAndMatchesProcessTotals() throws {
        let mainID = try XCTUnwrap(ThreadCPUSnapshot.currentMainThreadID())
        var usage = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
        let snapshot = try XCTUnwrap(ThreadCPUSnapshot.capture())
        let reference = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        XCTAssertFalse(snapshot.threads.isEmpty)
        XCTAssertEqual(Set(snapshot.threads.map(\.id)).count, snapshot.threads.count)
        let main = try XCTUnwrap(snapshot.threads.first { $0.id == mainID })
        XCTAssertEqual(main.queueLabel, "com.apple.main-thread")
        XCTAssertGreaterThan(main.cpuNanoseconds, 0)
        let process = Double(try XCTUnwrap(snapshot.processCPUNanoseconds)) / 1e9
        let terminated = Double(try XCTUnwrap(snapshot.terminatedThreadsCPUNanoseconds)) / 1e9
        // Same units as getrusage seconds (not Mach ticks), and live threads never exceed the process total.
        XCTAssertEqual(process, reference, accuracy: 0.05)
        XCTAssertLessThanOrEqual(terminated, process)
        let live = Double(snapshot.threads.reduce(0) { $0 + $1.cpuNanoseconds }) / 1e9
        XCTAssertLessThanOrEqual(live, process - terminated + 0.01)
        // rusage v6 Mach ticks convert to the same seconds; P-core time is a part of the total.
        let counters = try XCTUnwrap(snapshot.counters)
        XCTAssertEqual(Double(counters.cpuNanoseconds) / 1e9, reference, accuracy: 0.05)
        XCTAssertLessThanOrEqual(counters.pCoreCPUNanoseconds, counters.cpuNanoseconds + 1_000_000)
        XCTAssertGreaterThan(counters.instructions, 0)
        XCTAssertLessThanOrEqual(counters.pCoreInstructions, counters.instructions)
        XCTAssertEqual(ThreadCPUSnapshot.currentThreadQueue()?.id, mainID)
        XCTAssertEqual(ThreadCPUSnapshot.currentThreadQueue()?.label, "com.apple.main-thread")
        // global().sync would run on this (main) thread; async moves the call to a worker.
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var workerResult: UInt64? = 1
        DispatchQueue.global().async { workerResult = ThreadCPUSnapshot.currentMainThreadID(); done.signal() }
        done.wait()
        XCTAssertNil(workerResult)
    }
    @MainActor
    func testThreadProfileDeltasAreNonNegativeAndAccountForExitedThreads() throws {
        let mainID = try XCTUnwrap(ThreadCPUSnapshot.currentMainThreadID())
        var profile = ThreadCPUProfile(mainThreadID: mainID, begin: try XCTUnwrap(ThreadCPUSnapshot.capture()))
        burnCPU(milliseconds: 30)
        profile.observe(try XCTUnwrap(ThreadCPUSnapshot.capture()))
        let exitedID = try XCTUnwrap(Self.runExitingThread())
        // join can return just before the kernel thread is reaped; wait until no snapshot lists it.
        var finish = try XCTUnwrap(ThreadCPUSnapshot.capture())
        for _ in 0..<200 where finish.threads.contains(where: { $0.id == exitedID }) {
            usleep(10_000); finish = try XCTUnwrap(ThreadCPUSnapshot.capture())
        }
        XCTAssertFalse(finish.threads.contains { $0.id == exitedID })
        let report = profile.report(finish: finish, samples: 2)
        XCTAssertTrue(report.mainThreadIdentified)
        XCTAssertEqual(report.snapshots, 3)
        let main = try XCTUnwrap(report.classes["main"])
        XCTAssertEqual(main.threads, 1)
        XCTAssertEqual(main.survivingThreads, 1)
        XCTAssertGreaterThanOrEqual(main.cpuSeconds, 0.025)
        XCTAssertEqual(try XCTUnwrap(main.millisecondsPerSample), main.cpuSeconds * 500, accuracy: 1e-9)
        for (name, value) in report.classes {
            XCTAssertGreaterThanOrEqual(value.cpuSeconds, 0, name)
            XCTAssertGreaterThanOrEqual(value.exitedThreadsCPUSeconds, 0, name)
        }
        XCTAssertTrue(report.topThreads.allSatisfy { $0.cpuSeconds >= 0 })
        let process = try XCTUnwrap(report.processCPUSeconds)
        XCTAssertGreaterThanOrEqual(process, 0.065)
        XCTAssertGreaterThan(report.snapshotCPUSeconds, 0)
        // The created thread exited before finish, so its ~40 ms falls outside the surviving deltas.
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(report.exitedDuringRunCPUSeconds), 0.03)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(report.terminatedThreadsCPUSeconds), 0.03)
        XCTAssertEqual(report.survivingThreadsCPUSeconds + report.exitedDuringRunCPUSeconds!, process, accuracy: 1e-9)
        let levels = try XCTUnwrap(report.performanceLevels)
        XCTAssertEqual(levels.cpuMillisecondsPerSample, process * 500, accuracy: 5)
        XCTAssertEqual(levels.pCoreMillisecondsPerSample + levels.eCoreMillisecondsPerSample, levels.cpuMillisecondsPerSample, accuracy: 0.6)
        XCTAssertGreaterThan(levels.instructionsPerSample, 0)
    }
    func testDetachedProbeReportsCooperativeQueue() async throws {
        let reported = await Task.detached(priority: .utility) { ThreadCPUSnapshot.currentThreadQueue() }.value
        let probe = try XCTUnwrap(reported)
        XCTAssertTrue(probe.label.contains("cooperative"), probe.label)
        XCTAssertNotEqual(probe.id, 0)
    }
    func testThreadProfileAttributesClassesAndExitedThreads() throws {
        typealias T = ThreadCPUSnapshot.Thread
        let ms: UInt64 = 1_000_000
        let begin = ThreadCPUSnapshot(threads: [T(id: 1, name: "", queueLabel: "com.apple.main-thread", cpuNanoseconds: 100 * ms),
                                                T(id: 2, name: "com.apple.NSEventThread", queueLabel: nil, cpuNanoseconds: 50 * ms),
                                                T(id: 3, name: "", queueLabel: nil, cpuNanoseconds: 10 * ms)],
                                      processCPUNanoseconds: 1000 * ms, terminatedThreadsCPUNanoseconds: 200 * ms, captureCPUNanoseconds: ms,
                                      counters: .init(cpuNanoseconds: 1000 * ms, pCoreCPUNanoseconds: 600 * ms, instructions: 1_000_000_000,
                                                      cycles: 2_000_000_000, pCoreInstructions: 700_000_000, pCoreCycles: 1_200_000_000))
        var profile = ThreadCPUProfile(mainThreadID: 1, begin: begin)
        // Thread 3 runs pool work at this instant and exits before finish; thread 4 is created and named.
        profile.observe(ThreadCPUSnapshot(threads: [T(id: 1, name: "", queueLabel: nil, cpuNanoseconds: 130 * ms),
                                                    T(id: 3, name: "", queueLabel: "com.apple.root.utility-qos.cooperative", cpuNanoseconds: 25 * ms),
                                                    T(id: 4, name: "", queueLabel: "Amid.memory-pressure", cpuNanoseconds: 4 * ms)],
                                          processCPUNanoseconds: 1100 * ms, terminatedThreadsCPUNanoseconds: 200 * ms, captureCPUNanoseconds: ms))
        let finish = ThreadCPUSnapshot(threads: [T(id: 1, name: "", queueLabel: nil, cpuNanoseconds: 160 * ms),
                                                 T(id: 2, name: "com.apple.NSEventThread", queueLabel: nil, cpuNanoseconds: 52 * ms),
                                                 T(id: 4, name: "", queueLabel: nil, cpuNanoseconds: 6 * ms),
                                                 T(id: 5, name: "", queueLabel: nil, cpuNanoseconds: 3 * ms)],
                                       processCPUNanoseconds: 1200 * ms, terminatedThreadsCPUNanoseconds: 260 * ms, captureCPUNanoseconds: ms,
                                       counters: .init(cpuNanoseconds: 1200 * ms, pCoreCPUNanoseconds: 650 * ms, instructions: 1_400_000_000,
                                                       cycles: 2_600_000_000, pCoreInstructions: 900_000_000, pCoreCycles: 1_500_000_000))
        let unprobed = profile.report(finish: finish, samples: 4)
        XCTAssertEqual(unprobed.classes["unnamedNoQueueObserved"]?.cpuSeconds ?? -1, 0.003, accuracy: 1e-12)
        XCTAssertEqual(unprobed.queueProbes, 0)
        // Thread 5 later reports that it drained a cooperative queue, which reclassifies its whole delta.
        profile.recordQueueProbe(threadID: 5, label: "com.apple.root.user-initiated-qos.cooperative")
        let report = profile.report(finish: finish, samples: 4)
        XCTAssertEqual(report.queueProbes, 1)
        XCTAssertEqual(report.snapshots, 3)
        XCTAssertEqual(report.snapshotCPUSeconds, 0.003, accuracy: 1e-12)
        XCTAssertEqual(report.classes["main"]?.cpuSeconds ?? -1, 0.060, accuracy: 1e-12)
        XCTAssertEqual(report.classes["main"]?.millisecondsPerSample ?? -1, 15, accuracy: 1e-9)
        XCTAssertEqual(report.classes["otherNamed"]?.cpuSeconds ?? -1, 0.002, accuracy: 1e-12)
        XCTAssertEqual(report.classes["otherNamed"]?.names, ["com.apple.NSEventThread"])
        XCTAssertEqual(report.classes["cooperativePool"]?.cpuSeconds ?? -1, 0.018, accuracy: 1e-12)
        XCTAssertEqual(report.classes["cooperativePool"]?.exitedThreadsCPUSeconds ?? -1, 0.015, accuracy: 1e-12)
        XCTAssertEqual(report.classes["cooperativePool"]?.threads, 2)
        XCTAssertEqual(report.classes["cooperativePool"]?.survivingThreads, 1)
        XCTAssertEqual(report.classes["otherDispatchQueue"]?.cpuSeconds ?? -1, 0.006, accuracy: 1e-12)
        XCTAssertEqual(report.classes["otherDispatchQueue"]?.queueLabels, ["Amid.memory-pressure"])
        XCTAssertEqual(report.classes["unnamedNoQueueObserved"]?.cpuSeconds ?? -1, 0, accuracy: 1e-12)
        XCTAssertEqual(report.classes["unnamedNoQueueObserved"]?.threads, 0)
        let levels = try XCTUnwrap(report.performanceLevels)
        XCTAssertEqual(levels.cpuMillisecondsPerSample, 50, accuracy: 1e-9)
        XCTAssertEqual(levels.pCoreMillisecondsPerSample, 12.5, accuracy: 1e-9)
        XCTAssertEqual(levels.eCoreMillisecondsPerSample, 37.5, accuracy: 1e-9)
        XCTAssertEqual(levels.instructionsPerSample, 100_000_000, accuracy: 1e-3)
        XCTAssertEqual(levels.cyclesPerSample, 150_000_000, accuracy: 1e-3)
        XCTAssertEqual(levels.pCoreInstructionShare ?? -1, 0.5, accuracy: 1e-12)
        XCTAssertEqual(levels.cyclesPerInstruction ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(report.processCPUSeconds ?? -1, 0.2, accuracy: 1e-12)
        XCTAssertEqual(report.processMillisecondsPerSample ?? -1, 50, accuracy: 1e-9)
        XCTAssertEqual(report.terminatedThreadsCPUSeconds ?? -1, 0.06, accuracy: 1e-12)
        XCTAssertEqual(report.survivingThreadsCPUSeconds, 0.071, accuracy: 1e-12)
        XCTAssertEqual(report.exitedDuringRunCPUSeconds ?? -1, 0.129, accuracy: 1e-12)
        XCTAssertEqual(report.unobservedCPUSeconds ?? -1, 0.114, accuracy: 1e-12)
        XCTAssertEqual(report.threadsAtBegin, 3)
        XCTAssertEqual(report.threadsAtFinish, 4)
        XCTAssertEqual(report.distinctThreadsObserved, 5)
        XCTAssertEqual(report.topThreads.first?.threadClass, .main)
        XCTAssertTrue(report.mainThreadIdentified)
        XCTAssertFalse(ThreadCPUProfile(mainThreadID: nil, begin: begin).report(finish: finish, samples: 4).mainThreadIdentified)
        XCTAssertNil(profile.report(finish: finish, samples: 0).processMillisecondsPerSample)
    }
    func testThreadSnapshotReleasesThreadPortsAndList() throws {
        func sendReferences() -> mach_port_urefs_t {
            var references: mach_port_urefs_t = 0
            XCTAssertEqual(mach_port_get_refs(mach_task_self_, pthread_mach_thread_np(pthread_self()), MACH_PORT_RIGHT_SEND, &references), KERN_SUCCESS)
            return references
        }
        func portNames() -> Int {
            var names: mach_port_name_array_t?, types: mach_port_type_array_t?
            var nameCount: mach_msg_type_number_t = 0, typeCount: mach_msg_type_number_t = 0
            XCTAssertEqual(mach_port_names(mach_task_self_, &names, &nameCount, &types, &typeCount), KERN_SUCCESS)
            if let names { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: names)), vm_size_t(Int(nameCount) * MemoryLayout<mach_port_name_t>.stride)) }
            if let types { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: types)), vm_size_t(Int(typeCount) * MemoryLayout<mach_port_type_t>.stride)) }
            return Int(nameCount)
        }
        func footprint() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            XCTAssertEqual(status, KERN_SUCCESS)
            return info.phys_footprint
        }
        _ = ThreadCPUSnapshot.capture()
        let references = sendReferences(), names = portNames(), memory = footprint()
        for _ in 0..<1_000 { XCTAssertNotNil(ThreadCPUSnapshot.capture()) }
        // A leaked thread right would add 1,000 user references; a leaked list would add 1,000 pages (≥ 15.6 MiB).
        XCTAssertEqual(sendReferences(), references)
        XCTAssertLessThan(portNames() - names, 20)
        XCTAssertLessThan(Int64(footprint()) - Int64(memory), 8 << 20)
    }
}

import XCTest
@testable import AmidCore

final class FinishedChildrenTests: XCTestCase, @unchecked Sendable {
    private typealias Ended = FinishedChildren.Ended
    func testOnlyWhatSamplesDidNotShowIsCredited() {
        let limit: UInt64 = 1000
        XCTAssertEqual(FinishedChildren(ended: [:]).credit(1, grown: 300, limit: limit), 300, "Started and ended between two samples")
        XCTAssertEqual(FinishedChildren(ended: [5: Ended(parent: 1, counted: 200)]).credit(1, grown: 300, limit: limit), 100)
        XCTAssertEqual(FinishedChildren(ended: [5: Ended(parent: 1, counted: 400)]).credit(1, grown: 300, limit: limit), 0, "Never negative")
        XCTAssertEqual(FinishedChildren(ended: [5: Ended(parent: 2, counted: 200)]).credit(1, grown: 300, limit: limit), 300, "Another parent's child")
        XCTAssertEqual(FinishedChildren(ended: [:]).credit(1, grown: 1001, limit: limit), 0, "More than the cores could do is a miscount")
    }
    func testAWholeBranchThatEndedReachesTheFirstRunningParent() {
        let finished = FinishedChildren(ended: [5: Ended(parent: 4, counted: 10), 4: Ended(parent: 3, counted: 20), 3: Ended(parent: 1, counted: 30)])
        XCTAssertEqual(finished.alreadyCounted(1), 60); XCTAssertEqual(finished.credit(1, grown: 100, limit: 1000), 40)
        let loop = FinishedChildren(ended: [5: Ended(parent: 6, counted: 10), 6: Ended(parent: 5, counted: 10)]); XCTAssertEqual(loop.alreadyCounted(1), 0)
    }
    func testAnUnreadableChildLeavesTheParentAlone() {
        let finished = FinishedChildren(ended: [5: Ended(parent: 1, counted: nil), 6: Ended(parent: 1, counted: 50), 7: Ended(parent: 2, counted: nil)])
        XCTAssertNil(finished.alreadyCounted(1)); XCTAssertEqual(finished.credit(1, grown: 500, limit: 1000), 0); XCTAssertEqual(finished.credit(3, grown: 500, limit: 1000), 500)
    }

    private final class Account: ChildCPUAccount {
        var parent: Int32, children: UInt64 = 0, childrenRead: UInt64, childrenUnknown = false, ignoresChildren = false, zombie: Bool
        init(parent: Int32 = 1, read: UInt64 = 0, zombie: Bool = false) { self.parent = parent; childrenRead = read; self.zombie = zombie }
    }
    private func settle(_ accounts: [Int32: Account], _ ended: [Int32: Ended], gone: Set<Int32> = []) -> [Int32: UInt64] {
        FinishedChildren.settle(accounts, ended: ended, limit: 100_000) { pid, _ in gone.contains(pid) }
    }
    func testAnEndedProcessPassesOnWhatItCollectedOnlyOnce() {
        // 20 started 30, which did 1000 while listed. Both ended, but 10 collects 20 only in the next interval.
        let top = Account(), middle = Account(parent: 10, zombie: true)
        XCTAssertEqual(settle([10: top, 20: middle], [30: Ended(parent: 20, counted: 1000)]), [:])
        top.childrenRead = 1050 // 1000 already shown for 30, and 50 that 20 did itself.
        XCTAssertEqual(settle([10: top], [20: middle.ended(ownCPU: 0)]), [10: 50])
        let blind = Account(parent: 10, zombie: true); _ = settle([20: blind], [30: Ended(parent: 20, counted: nil)])
        XCTAssertNil(blind.ended(ownCPU: 5).counted, "Its total holds CPU that was never readable")
    }
    func testABranchCollectedDuringASampleWaitsForTheNextOne() {
        // 30 was read, then 20 collected it, ended, and was collected by 10, all before 20 and 10 were read.
        let top = Account(read: 350), leaf = Account(parent: 20), other = Account(parent: 20)
        XCTAssertEqual(settle([10: top, 30: leaf, 31: other], [20: Ended(parent: 10, counted: 50)], gone: [30]), [:], "30 is already on this sample's list")
        XCTAssertEqual(leaf.parent, 10); XCTAssertEqual(other.parent, 20, "Still running, so macOS will say who has it now")
        XCTAssertEqual(settle([10: top], [30: leaf.ended(ownCPU: 280)]), [10: 20]); XCTAssertEqual(top.children, 350)
    }
    func testAnEndedProcessOfUnknownAgeIsNeverCreditedEvenWhenCollectedDuringASample() {
        // It was already waiting at the first sample, so nobody knows how much of its CPU is old.
        let parent = Account(), waiting = Account(parent: 10, zombie: true); FinishedChildren.restart([10: parent, 20: waiting])
        parent.childrenRead = 500; XCTAssertEqual(settle([10: parent, 20: waiting], [:], gone: [20]), [:])
        XCTAssertEqual(settle([10: parent], [20: waiting.ended(ownCPU: nil)]), [10: 0]); XCTAssertEqual(parent.children, 500)
    }
    func testAParentThatIgnoredItsChildrenPassesOnNothing() {
        let ignoring = Account(parent: 10, read: 2000); ignoring.ignoresChildren = true
        XCTAssertNil(ignoring.ended(ownCPU: 5).counted); XCTAssertEqual(settle([10: Account(read: 2005)], [20: ignoring.ended(ownCPU: 5)]), [10: 0])
    }
    func testAnIntervalThatCouldNotBeSettledIsNotShownLater() {
        let parent = Account(read: 2000), waiting = Account(parent: 10, zombie: true)
        FinishedChildren.restart([10: parent, 20: waiting])
        XCTAssertEqual(settle([10: parent], [:]), [:]); XCTAssertNil(waiting.ended(ownCPU: 5).counted)
        parent.childrenRead = 2100; XCTAssertEqual(settle([10: parent], [:]), [10: 100], "Later work counts as usual")
    }

    /// A shell that runs one line at a time, in its own process.
    private final class Shell: @unchecked Sendable {
        let process = Process(), input = Pipe(), output = Pipe()
        init(_ executable: String = "/bin/bash", _ arguments: [String] = []) throws {
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
            process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice; try process.run()
        }
        func send(_ line: String) { input.fileHandleForWriting.write(Data((line + "\n").utf8)) }
        func ask(_ line: String) -> String {
            send(line + "; echo; echo END"); var text = ""
            while !text.contains("END\n") { let data = output.fileHandleForReading.availableData; if data.isEmpty { break }; text += String(decoding: data, as: UTF8.self) }
            return text
        }
        /// The shell's own count of CPU seconds: itself plus the children it has collected.
        func seconds() -> Double {
            ask("times").components(separatedBy: .whitespacesAndNewlines).filter { $0.hasSuffix("s") && $0.contains("m") }.reduce(0) { total, part in
                let pieces = part.dropLast().split(separator: "m"); return total + (Double(pieces[0]) ?? 0) * 60 + (Double(pieces[1]) ?? 0)
            }
        }
        // No blocking `waitUntilExit()` here: in an async test it can starve the queue that delivers the exit.
        deinit { process.terminate() }
    }
    private let burn = "i=0; while [ $i -lt 120000 ]; do i=$((i+1)); done"
    /// CPU seconds a snapshot shows for a process and what it started.
    private func shown(_ snapshot: Snapshot, _ root: Int32, over seconds: Double) -> Double {
        let family = snapshot.processes.filter { $0.identity.pid == root || $0.parentPID == root }
        return family.reduce(0) { $0 + ($1.cpuPercent ?? 0) } / 100 * seconds
    }

    func testCommandsThatFinishBetweenSamplesAreCounted() async throws {
        let shell = try Shell(), pid = shell.process.processIdentifier; _ = shell.ask("true")
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample(); let before = shell.seconds(), first = await sampler.sample()
        _ = shell.ask("for n in 1 2 3; do bash -c '\(burn)'; done")
        let spent = shell.seconds() - before, second = await sampler.sample()
        let counted = shown(second, pid, over: second.timestamp.timeIntervalSince(first.timestamp))
        XCTAssertGreaterThan(spent, 0.1); XCTAssertEqual(counted, spent, accuracy: spent * 0.25 + 0.03)
        XCTAssertFalse(second.processes.contains { $0.parentPID == pid }, "They had all ended")
        let third = await sampler.sample(); XCTAssertLessThan(shown(third, pid, over: third.timestamp.timeIntervalSince(second.timestamp)), 0.03, "Counted once")
    }
    func testANewProcessCountsFromItsFirstReading() async throws {
        let shell = try Shell(), pid = shell.process.processIdentifier; _ = shell.ask("true")
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample(); let first = await sampler.sample()
        shell.send("bash -c '\(burn); echo burned; sleep 5'"); _ = shell.output.fileHandleForReading.availableData
        let second = await sampler.sample(), child = try XCTUnwrap(second.processes.first { $0.parentPID == pid })
        let counted = try XCTUnwrap(child.cpuPercent, "Not unknown until the next sample") / 100 * second.timestamp.timeIntervalSince(first.timestamp)
        XCTAssertGreaterThan(counted, 0.05)
    }
    func testWorkSeenWhileAChildRanIsNotCountedAgainWhenItEnds() async throws {
        let shell = try Shell(), pid = shell.process.processIdentifier; _ = shell.ask("true")
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample(); let before = shell.seconds()
        var last = await sampler.sample(), total = 0.0, watched = 0.0
        shell.send("bash -c '\(burn); \(burn); \(burn); \(burn)'")
        for step in 0..<9 {
            if step == 8 { _ = shell.ask("true") } else { try await Task.sleep(for: .milliseconds(150)) }
            let next = await sampler.sample(), interval = next.timestamp.timeIntervalSince(last.timestamp); last = next
            total += shown(next, pid, over: interval)
            watched += next.processes.filter { $0.parentPID == pid }.reduce(0) { $0 + ($1.cpuPercent ?? 0) } / 100 * interval
        }
        let spent = shell.seconds() - before
        XCTAssertGreaterThan(watched, 0.05, "The child was seen running, and counted from its first sample")
        XCTAssertEqual(total, spent, accuracy: spent * 0.25 + 0.03)
    }
    func testAShortCommandCollectedLateStillCounts() async throws {
        // It starts and ends between two samples, and is still waiting to be collected at the second.
        let perl = "$|=1; my $p; while(<STDIN>){ if(/go/){ pipe(my $r,my $w); $p=fork(); if(!$p){ my $i=0; $i++ while $i<6000000; exit 0 } close $w; <$r>; select(undef,undef,undef,0.3); print \"ended\\n\" } else { waitpid($p,0); print \"collected\\n\" } }"
        let shell = try Shell("/usr/bin/perl", ["-e", perl]), pid = shell.process.processIdentifier
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample(); _ = await sampler.sample()
        shell.send("go"); _ = shell.output.fileHandleForReading.availableData
        let waiting = await sampler.sample(); XCTAssertLessThan(waiting.processes.first { $0.identity.pid == pid }?.cpuPercent ?? 0, 5)
        shell.send("collect"); _ = shell.output.fileHandleForReading.availableData; try await Task.sleep(for: .milliseconds(300))
        let after = await sampler.sample(), seconds = (after.processes.first { $0.identity.pid == pid }?.cpuPercent ?? 0) / 100 * after.timestamp.timeIntervalSince(waiting.timestamp)
        XCTAssertGreaterThan(seconds, 0.05, "Its CPU shows once Perl has collected it")
    }
    func testWorkCollectedWhileTheProcessListCouldNotBeReadIsNotShownLater() async throws {
        let perl = "$|=1; my $p; while(<STDIN>){ if(/go/){ $p=fork(); if(!$p){ alarm 20; my $i=0; $i++ while 1 } print \"started\\n\" } else { kill 9,$p; waitpid($p,0); print \"collected\\n\" } }"
        let shell = try Shell("/usr/bin/perl", ["-e", perl]), pid = shell.process.processIdentifier
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample()
        shell.send("go"); _ = shell.output.fileHandleForReading.availableData
        for _ in 0..<2 { try await Task.sleep(for: .milliseconds(300)); _ = await sampler.sample() }
        shell.send("stop"); _ = shell.output.fileHandleForReading.availableData
        await sampler.failNextProcessListForTesting()
        for _ in 0..<4 {
            let sample = await sampler.sample(); XCTAssertLessThan(sample.processes.first { $0.identity.pid == pid }?.cpuPercent ?? 0, 20)
            try await Task.sleep(for: .milliseconds(200))
        }
    }
    /// Perl starts one process, which runs `work` and ends; Perl collects it only when told, then prints its own count of that CPU.
    /// The pipe closes when the last process doing `work` ends, however long a busy Mac takes over it.
    private func collectedLate(_ work: String, firstSampleAfterItEnded: Bool) async throws -> (shown: Double, truth: Double) {
        let perl = "$|=1; my $p; while(<STDIN>){ if(/go/){ pipe(my $r,my $w); $p=fork(); if(!$p){ \(work); exit 0 } close $w; <$r>; select(undef,undef,undef,0.3); print \"ended\\n\" } else { waitpid($p,0); my @t=times; print $t[2]+$t[3],\"\\n\" } }"
        let shell = try Shell("/usr/bin/perl", ["-e", perl]), pid = shell.process.processIdentifier, sampler = Sampler(mode: .incremental())
        if !firstSampleAfterItEnded { _ = await sampler.sample() }
        shell.send("go"); _ = shell.output.fileHandleForReading.availableData; var last = await sampler.sample(), shown = 0.0
        shell.send("collect"); let truth = Double(String(decoding: shell.output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(300)); let next = await sampler.sample()
            shown += (next.processes.first { $0.identity.pid == pid }?.cpuPercent ?? 0) / 100 * next.timestamp.timeIntervalSince(last.timestamp); last = next
        }
        return (shown, truth)
    }
    func testAnEndedProcessThatIgnoredItsChildrenIsNotCreditedTwiceTheirWork() async throws {
        let result = try await collectedLate("$SIG{CHLD}='IGNORE'; if(!fork()){ 1 while (times)[0] < 0.3; exit 0 } wait()", firstSampleAfterItEnded: false)
        XCTAssertLessThan(result.shown, 0.1, "macOS passes the 0.3 s on as 0.6")
    }
    func testWorkFromBeforeTheFirstSampleIsNeverShown() async throws {
        let result = try await collectedLate("1 while (times)[0] < 0.3", firstSampleAfterItEnded: true)
        XCTAssertGreaterThan(result.truth, 0.25); XCTAssertLessThan(result.shown, 0.1)
    }
    func testWorkCollectedLateThroughAnEndedParentIsNotCountedTwice() async throws {
        // Perl starts a process that starts a worker, and collects it only when told.
        let perl = "$|=1; my $p; while(<STDIN>){ if(/go/){ $p=fork(); if(!$p){ my $w=fork(); if(!$w){ 1 while (times)[0] < 0.6; exit 0 } waitpid($w,0); exit 0 } print \"started\\n\" } else { waitpid($p,0); my @t=times; print $t[2]+$t[3],\"\\n\" } }"
        let shell = try Shell("/usr/bin/perl", ["-e", perl]), pid = shell.process.processIdentifier
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample(); var last = await sampler.sample()
        shell.send("go"); _ = shell.output.fileHandleForReading.availableData
        var watched = 0.0, collected = 0.0, truth = 0.0
        // Watch until the worker has ended, collect it, then look twice more.
        var seen = false, left = 2
        for _ in 0..<200 where left > 0 {
            if seen && !last.processes.contains(where: { $0.parentPID == pid }) { left -= 1 }
            if left == 1 && truth == 0 { shell.send("collect"); truth = Double(String(decoding: shell.output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
            try await Task.sleep(for: .milliseconds(150))
            let next = await sampler.sample(), interval = next.timestamp.timeIntervalSince(last.timestamp); last = next
            let middle = Set(next.processes.filter { $0.parentPID == pid }.map(\.identity.pid)); if !middle.isEmpty { seen = true }
            watched += next.processes.filter { middle.contains($0.identity.pid) || middle.contains($0.parentPID) }.reduce(0) { $0 + ($1.cpuPercent ?? 0) } / 100 * interval
            collected += (next.processes.first { $0.identity.pid == pid }?.cpuPercent ?? 0) / 100 * interval
        }
        XCTAssertGreaterThan(truth, 0.5); XCTAssertGreaterThan(watched, 0.3, "The worker was seen running")
        XCTAssertEqual(watched + collected, truth, accuracy: truth * 0.25, "Nothing counts twice or goes missing, by Perl's own count")
    }
    func testAnEndedProcessIsNotListedWhileItWaitsForItsParent() async throws {
        // The shell becomes `sleep`, which never collects the child it inherited.
        let shell = try Shell("/bin/bash", ["-c", "sleep 30 & echo $!; exec sleep 30"]), pid = shell.process.processIdentifier
        let child = try XCTUnwrap(Int32(String(decoding: shell.output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        // The second sampler treats the child as long known, so it takes the one-read path that a zombie still answers.
        let samplers = [Sampler(mode: .incremental()), Sampler(mode: .incremental(metadataRefresh: 3600, youngProcessAge: 0, markerRefresh: 3600))]
        for sampler in samplers { let running = await sampler.sample(); XCTAssertTrue(running.processes.contains { $0.identity.pid == child }) }
        kill(child, SIGTERM); var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for _ in 0..<100 where proc_pidpath(child, &path, UInt32(path.count)) > 0 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(kill(child, 0), 0, "Still held as a zombie")
        for sampler in samplers + samplers { let later = await sampler.sample(); XCTAssertFalse(later.processes.contains { $0.identity.pid == child }); XCTAssertTrue(later.processes.contains { $0.identity.pid == pid }) }
    }
    func testAParentThatIgnoresItsChildrenIsNotCreditedTwiceTheirWork() async throws {
        let perl = "$SIG{CHLD}='IGNORE'; $|=1; print \"ready\\n\"; while(<STDIN>){ my $p=fork(); if(!$p){ my $i=0; $i++ while $i<6000000; exit 0 } waitpid($p,0); print \"done\\n\" }"
        let shell = try Shell("/usr/bin/perl", ["-e", perl]), pid = shell.process.processIdentifier; _ = shell.output.fileHandleForReading.availableData
        let sampler = Sampler(mode: .incremental()); _ = await sampler.sample(); let first = await sampler.sample()
        shell.send("go"); _ = shell.output.fileHandleForReading.availableData
        let second = await sampler.sample()
        XCTAssertLessThan(shown(second, pid, over: second.timestamp.timeIntervalSince(first.timestamp)), 0.05)
    }
}

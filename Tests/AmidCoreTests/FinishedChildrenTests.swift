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
        shell.send("bash -c '\(burn); sleep 5'"); try await Task.sleep(for: .milliseconds(700))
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
    func testAnEndedProcessIsNotListedWhileItWaitsForItsParent() async throws {
        // The shell becomes `sleep`, which never collects the child it inherited.
        let shell = try Shell("/bin/bash", ["-c", "sleep 0.6 & echo $!; exec sleep 30"]), pid = shell.process.processIdentifier
        let child = try XCTUnwrap(Int32(String(decoding: shell.output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        // The second sampler treats the child as long known, so it takes the one-read path that a zombie still answers.
        let samplers = [Sampler(mode: .incremental()), Sampler(mode: .incremental(metadataRefresh: 3600, youngProcessAge: 0, markerRefresh: 3600))]
        for sampler in samplers { let running = await sampler.sample(); XCTAssertTrue(running.processes.contains { $0.identity.pid == child }) }
        try await Task.sleep(for: .seconds(1)); XCTAssertEqual(kill(child, 0), 0, "Still held as a zombie")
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

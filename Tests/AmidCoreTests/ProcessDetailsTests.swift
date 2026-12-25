import XCTest
@testable import AmidCore

final class ProcessDetailsTests: XCTestCase, @unchecked Sendable {
    private func process() -> ProcessSample {
        ProcessSample(identity: .init(bootID: "fixture", pid: 100, uid: 501, startSeconds: 1, startMicroseconds: 0),
            executable: "/fixture/long-current-executable", name: "Long current fixture name", runtime: "Fixture runtime",
            cpuPercent: 1, memoryBytes: 100, memoryMethod: .footprint,
            workingDirectory: "/fixture/current-working-directory", projectPath: "/fixture/current-project",
            applicationID: "fixture.current.application", applicationName: "Current fixture application", groupingReason: "Current derived reason",
            endpoints: [.init(address: "fd00:0000:0000:0000:0000:0000:0000:0001", port: 4000, family: "IPv6", scope: "Interface")],
            portAvailability: .available, observedSince: Date(timeIntervalSince1970: 1))
    }
    private func encoded(_ samples: [ProcessSample]) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(samples)
    }
    /// The same process read again: equal values in new strings.
    private func reread() throws -> ProcessSample { try JSONDecoder().decode([ProcessSample].self, from: encoded([process()]))[0] }

    func testUnchangedDetailsAreSharedAndMeasurementsStayCurrent() throws {
        let earlier = process()
        var fresh = try reread(); fresh.cpuPercent = 42; fresh.memoryBytes = nil; fresh.parentPID = 7
        let expected = try encoded([fresh])
        XCTAssertFalse(fresh.sharesDetails(with: earlier))
        fresh.shareDetails(with: earlier)
        XCTAssertTrue(fresh.sharesDetails(with: earlier))
        XCTAssertEqual(try encoded([fresh]), expected)
        var copy = fresh; copy.name = "Changed copy"
        XCTAssertEqual(fresh.name, earlier.name, "Changing one sample never changes another that shared its details")
    }
    func testAnyChangedDetailKeepsTheFreshReading() throws {
        let earlier = process()
        let changes: [(String, (inout ProcessSample) -> Void)] = [
            ("identity", { $0.identity.startMicroseconds += 1 }), ("executable", { $0.executable = "/fixture/other" }), ("name", { $0.name = "Other" }),
            ("runtime", { $0.runtime = nil }), ("directory", { $0.workingDirectory = nil }), ("project", { $0.projectPath = "/fixture/other" }),
            ("application", { $0.applicationID = "other" }), ("title", { $0.applicationName = "Other" }), ("reason", { $0.groupingReason = "Other" }),
            ("endpoints", { $0.endpoints[0].port += 1 }), ("ports", { $0.portAvailability = .denied }), ("since", { $0.observedSince += 1 })]
        for (label, change) in changes {
            var fresh = try reread(); change(&fresh)
            let expected = try encoded([fresh])
            fresh.shareDetails(with: earlier)
            XCTAssertFalse(fresh.sharesDetails(with: earlier), label)
            XCTAssertEqual(try encoded([fresh]), expected, label)
        }
        // Swift calls these two spellings equal; their bytes differ.
        var composed = earlier, decomposed = earlier
        composed.name = "caf\u{00e9}"; decomposed.name = "cafe\u{0301}"
        XCTAssertEqual(composed.name, decomposed.name)
        decomposed.shareDetails(with: composed)
        XCTAssertEqual(Array(decomposed.name.utf8), Array("cafe\u{0301}".utf8))
    }
    func testEncodingStaysOneFlatObject() throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded([process()])) as? [[String: Any]])[0]
        XCTAssertEqual(Set(object.keys), ["identity", "parentPID", "executable", "name", "runtime", "cpuPercent", "memoryBytes", "memoryMethod", "workingDirectory",
                                          "projectPath", "applicationID", "applicationName", "groupingReason", "endpoints", "portAvailability", "observedSince"])
        XCTAssertEqual(try encoded([reread()]), try encoded([process()]))
    }
    func testSameBytesIsUTF8IdentityNotCanonicalEquality() {
        let composed = "Caf\u{00E9} server", decomposed = "Cafe\u{0301} server"
        XCTAssertEqual(composed, decomposed)
        XCTAssertFalse(sameBytes(composed, decomposed))
        let long = "/fixture/a-path-longer-than-fifteen-bytes"
        XCTAssertTrue(sameBytes(long, long))
        XCTAssertTrue(sameBytes(long, String(decoding: Array(long.utf8), as: UTF8.self)))
        XCTAssertTrue(sameBytes("short", "short"))
        XCTAssertFalse(sameBytes("short", "shorter"))
        XCTAssertTrue(sameBytes("", ""))
        XCTAssertFalse(sameBytes("", "x"))
        // Longer than a small string: contiguous storage, pointer and memcmp paths.
        let longComposed = "/fixture/a-long-path/caf\u{00E9}-server", longDecomposed = "/fixture/a-long-path/cafe\u{0301}-server"
        XCTAssertEqual(longComposed, longDecomposed); XCTAssertFalse(sameBytes(longComposed, longDecomposed))
        // Same UTF-8 length, canonically equal, different byte order of combining marks.
        let ordered = "/fixture/long-name-x\u{0323}\u{0301}", reordered = "/fixture/long-name-x\u{0301}\u{0323}"
        XCTAssertEqual(ordered, reordered); XCTAssertEqual(ordered.utf8.count, reordered.utf8.count)
        XCTAssertFalse(sameBytes(ordered, reordered))
        XCTAssertTrue(sameBytes(NSString(string: longComposed) as String, longComposed))
        XCTAssertFalse(sameBytes("short", longComposed))
    }
    func testSamplerConstructionAndResetRetainNoProcesses() async throws {
        let sampler = Sampler()
        let initial = await sampler.trackedProcessCount
        XCTAssertEqual(initial, 0)
        let sample = await sampler.sample()
        guard sample.availability == .available, !sample.processes.isEmpty else {
            throw XCTSkip("Native collection unavailable or empty; cannot prove nonempty string-reference reset.")
        }
        let populated = await sampler.trackedProcessCount
        XCTAssertGreaterThan(populated, 0)
        XCTAssertEqual(populated, Set(sample.processes.map(\.identity)).count)
        await sampler.resetBaselines()
        let reset = await sampler.trackedProcessCount
        XCTAssertEqual(reset, 0)
    }
}

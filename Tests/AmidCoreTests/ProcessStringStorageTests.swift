import XCTest
import CAmid
@testable import AmidCore

final class ProcessStringStorageTests: XCTestCase, @unchecked Sendable {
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
    func testFreshChangesAndUnknownValuesRemainByteForByteCurrent() throws {
        var storage = ProcessStringStorage()
        var first = [process()]; storage.reuseStorage(in: &first)
        var changed = process()
        changed.executable = "/fixture/different-executable"; changed.name = "Different name"
        changed.runtime = nil; changed.workingDirectory = nil; changed.projectPath = nil
        changed.applicationID = "different-app"; changed.applicationName = "Different app"; changed.groupingReason = "Different evidence"
        changed.endpoints = [.init(address: "fd00::2", port: 5000, family: "IPv6", scope: "All interfaces")]
        changed.cpuPercent = nil; changed.memoryBytes = nil; changed.memoryMethod = .unavailable; changed.portAvailability = .denied
        var fresh = [changed]; let expected = try encoded(fresh)
        storage.reuseStorage(in: &fresh)
        XCTAssertEqual(try encoded(fresh), expected)
        var restored = [process()]; let restoredExpected = try encoded(restored)
        storage.reuseStorage(in: &restored)
        XCTAssertEqual(try encoded(restored), restoredExpected)
    }
    func testCanonicalUnicodeEqualityDoesNotReplaceFreshUTF8() throws {
        var storage = ProcessStringStorage()
        var first = process(); first.executable = "/fixture/caf\u{00e9}"; first.workingDirectory = "/fixture/caf\u{00e9}"
        var previous = [first]; storage.reuseStorage(in: &previous)
        var changed = first; changed.executable = "/fixture/cafe\u{0301}"; changed.workingDirectory = "/fixture/cafe\u{0301}"
        XCTAssertEqual(first.executable, changed.executable) // Swift canonical equality; bytes differ.
        var fresh = [changed]; let expected = try encoded(fresh)
        storage.reuseStorage(in: &fresh)
        XCTAssertEqual(try encoded(fresh), expected)
        XCTAssertEqual(Array(fresh[0].executable.utf8), Array(changed.executable.utf8))
    }
    func testSameBytesIsUTF8IdentityNotCanonicalEquality() {
        let composed = "Caf\u{00E9} server", decomposed = "Cafe\u{0301} server"
        XCTAssertEqual(composed, decomposed)
        XCTAssertFalse(ProcessStringStorage.sameBytes(composed, decomposed))
        let long = "/fixture/a-path-longer-than-fifteen-bytes"
        XCTAssertTrue(ProcessStringStorage.sameBytes(long, long))
        XCTAssertTrue(ProcessStringStorage.sameBytes(long, String(decoding: Array(long.utf8), as: UTF8.self)))
        XCTAssertTrue(ProcessStringStorage.sameBytes("short", "short"))
        XCTAssertFalse(ProcessStringStorage.sameBytes("short", "shorter"))
        XCTAssertTrue(ProcessStringStorage.sameBytes("", ""))
        XCTAssertFalse(ProcessStringStorage.sameBytes("", "x"))
        // Longer than a small string: contiguous storage, pointer and memcmp paths.
        let longComposed = "/fixture/a-long-path/caf\u{00E9}-server", longDecomposed = "/fixture/a-long-path/cafe\u{0301}-server"
        XCTAssertEqual(longComposed, longDecomposed); XCTAssertFalse(ProcessStringStorage.sameBytes(longComposed, longDecomposed))
        // Same UTF-8 length, canonically equal, different byte order of combining marks.
        let ordered = "/fixture/long-name-x\u{0323}\u{0301}", reordered = "/fixture/long-name-x\u{0301}\u{0323}"
        XCTAssertEqual(ordered, reordered); XCTAssertEqual(ordered.utf8.count, reordered.utf8.count)
        XCTAssertFalse(ProcessStringStorage.sameBytes(ordered, reordered))
        XCTAssertTrue(ProcessStringStorage.sameBytes(NSString(string: longComposed) as String, longComposed))
        XCTAssertFalse(ProcessStringStorage.sameBytes("short", longComposed))
    }
    func testLongCachedKernelNameMatchesOnlyIdenticalBytes() {
        func name(_ bytes: [UInt8]) -> AmidCounters { var c = AmidCounters(); withUnsafeMutableBytes(of: &c.name) { $0.copyBytes(from: bytes + [0]) }; return c }
        let long = "a-process-name-longer-than-small"
        var exact = name(Array(long.utf8)); XCTAssertTrue(cStringHasBytes(&exact.name, of: long))
        var composed = name(Array("long-process-caf\u{00E9}-name".utf8))
        XCTAssertTrue(cStringHasBytes(&composed.name, of: "long-process-caf\u{00E9}-name"))
        XCTAssertFalse(cStringHasBytes(&composed.name, of: "long-process-cafe\u{0301}-name"))
    }
    func testCachedNameMatchRequiresTerminatedIdenticalBytes() {
        func array(_ bytes: [UInt8]) -> (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar) {
            var padded = bytes.map { CChar(bitPattern: $0) } + Array(repeating: 0, count: max(0, 8 - bytes.count))
            padded = Array(padded.prefix(8))
            return (padded[0], padded[1], padded[2], padded[3], padded[4], padded[5], padded[6], padded[7])
        }
        var short = array(Array("node".utf8)); XCTAssertTrue(cStringHasBytes(&short, of: "node"))
        XCTAssertFalse(cStringHasBytes(&short, of: "nodejs")); XCTAssertFalse(cStringHasBytes(&short, of: "nod"))
        var composed = array(Array("caf\u{00E9}".utf8)); XCTAssertTrue(cStringHasBytes(&composed, of: "caf\u{00E9}"))
        XCTAssertFalse(cStringHasBytes(&composed, of: "cafe\u{0301}"))
        // Malformed kernel bytes never match; the caller decodes them with the existing replacement behavior.
        var malformed = array([0x61, 0xFF, 0x62]); XCTAssertFalse(cStringHasBytes(&malformed, of: String(decoding: [0x61, 0xFF, 0x62], as: UTF8.self)))
        var unterminated = array(Array("abcdefgh".utf8)); XCTAssertFalse(cStringHasBytes(&unterminated, of: "abcdefgh"))
        var empty = array([]); XCTAssertTrue(cStringHasBytes(&empty, of: "")); XCTAssertFalse(cStringHasBytes(&empty, of: "a"))
    }
    func testFullIdentityDepartureEmptyAndResetBoundReferences() throws {
        var storage = ProcessStringStorage()
        var a = process(), b = process(), c = process()
        b.identity.uid += 1; c.identity.startMicroseconds += 1
        var samples = [a, b, c]; storage.reuseStorage(in: &samples)
        XCTAssertEqual(storage.retainedIdentityCount, 3)
        a.endpoints = []
        var onlyCurrent = [a]; let expected = try encoded(onlyCurrent)
        storage.reuseStorage(in: &onlyCurrent)
        XCTAssertEqual(storage.retainedIdentityCount, 1)
        XCTAssertEqual(try encoded(onlyCurrent), expected)
        var empty: [ProcessSample] = []; storage.reuseStorage(in: &empty)
        XCTAssertEqual(storage.retainedIdentityCount, 0)
        storage.reuseStorage(in: &samples); storage.reset()
        XCTAssertEqual(storage.retainedIdentityCount, 0)
    }
    func testSamplerConstructionAndResetRetainNoStringMetadata() async throws {
        let sampler = Sampler()
        let initial = await sampler.retainedStringIdentityCount
        XCTAssertEqual(initial, 0)
        let sample = await sampler.sample()
        guard sample.availability == .available, !sample.processes.isEmpty else {
            throw XCTSkip("Native collection unavailable or empty; cannot prove nonempty string-reference reset.")
        }
        let populated = await sampler.retainedStringIdentityCount
        XCTAssertGreaterThan(populated, 0)
        XCTAssertEqual(populated, Set(sample.processes.map(\.identity)).count)
        await sampler.resetBaselines()
        let reset = await sampler.retainedStringIdentityCount
        XCTAssertEqual(reset, 0)
    }
}

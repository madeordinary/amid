import XCTest
@testable import AmidCore

/// Every installed version of one tool is one application, so exclusions and names survive its updates.
final class ApplicationIdentityTests: XCTestCase {
    private let identity = ProcessIdentity(bootID: "b", pid: 7, uid: 501, startSeconds: 1, startMicroseconds: 0)

    func testVersionFoldersOfOneToolShareAnIdentity() {
        let groups: [(String, [String])] = [
            ("executable:/Users/me/.local/share/claude/versions/*",
             ["executable:/Users/me/.local/share/claude/versions/2.1.332", "executable:/Users/me/.local/share/claude/versions/2.1.340-rc.1",
              "bundle:/Users/me/.local/share/claude/versions/bundles/2.1.358@2e91923ba1d1.3afb2045/claude.app",
              "bundle:/Users/me/.local/share/claude/versions/bundles/2.1.360/claude.app"]),
            ("executable:/Users/me/.nvm/versions/node/*/bin/node",
             ["executable:/Users/me/.nvm/versions/node/v22.0.0/bin/node", "executable:/Users/me/.nvm/versions/node/v24.22.1/bin/node"]),
            ("executable:/opt/homebrew/Cellar/node/*/bin/node",
             ["executable:/opt/homebrew/Cellar/node/25.2.1/bin/node", "executable:/opt/homebrew/Cellar/node/25.2.1_1/bin/node", "executable:/opt/homebrew/Cellar/node/25.3/bin/node"]),
            ("executable:/Users/me/.codex/packages/standalone/releases/*/bin/codex",
             ["executable:/Users/me/.codex/packages/standalone/releases/0.179.0-aarch64-apple-darwin/bin/codex",
              "executable:/Users/me/.codex/packages/standalone/releases/0.180.0-aarch64-apple-darwin/bin/codex"]),
            ("bundle:/opt/homebrew/Cellar/python@3.13/*/Frameworks/Python.framework/Versions/*/Resources/Python.app",
             ["bundle:/opt/homebrew/Cellar/python@3.13/3.13.1/Frameworks/Python.framework/Versions/3.13/Resources/Python.app",
              "bundle:/opt/homebrew/Cellar/python@3.13/3.13.9_1/Frameworks/Python.framework/Versions/3.13/Resources/Python.app"])
        ]
        for (stable, versions) in groups {
            for version in versions { XCTAssertEqual(ApplicationIdentity.canonical(version), stable, version) }
            XCTAssertEqual(ApplicationIdentity.canonical(stable), stable, "A second pass changes nothing")
        }
    }

    func testUnversionedAndUnrelatedPathsKeepTheirExactIdentity() {
        for id in ["bundle:/Applications/Safari.app", "executable:/usr/libexec/trustd", "executable:/opt/homebrew/bin/python3.12",
                   "bundle:/Applications/1.0.0-beta.app", "bundle:/Applications/2.1.0@build.app",
                   "executable:/private/tmp/1.0", "executable:/private/tmp/2.0", "executable:/Users/me/7.2-server/run", "executable:/Users/me/v2/run",
                   "executable:/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/x", "executable:/Users/me/1..2/run",
                   "executable:/Users/me/claude/versions/latest", "process:b:501:7:1:0", "", "owned.fixture"] {
            XCTAssertEqual(ApplicationIdentity.canonical(id), id)
        }
        XCTAssertNotEqual(ApplicationIdentity.canonical("executable:/Users/me/.local/share/claude/versions/2.1.333/bin/python3"),
                          "executable:/Users/me/.local/share/claude/versions/*", "A program nested in a release is not the release")
    }

    func testSamplerNamesTheToolAndKeepsTheVersionAsEvidence() {
        let old = Sampler.application(executable: "/Users/me/.local/share/claude/versions/2.1.332", identity: identity, name: "2.1.332")
        let new = Sampler.application(executable: "/Users/me/.local/share/claude/versions/bundles/2.1.358@2e91.3afb/claude.app/Contents/MacOS/claude", identity: identity, name: "claude")
        XCTAssertEqual(old.0, new.0); XCTAssertEqual(old.1, "claude"); XCTAssertEqual(new.1, "claude")
        XCTAssertTrue(old.2.contains("2.1.332"), old.2)
        XCTAssertTrue(new.2.contains("2.1.358"), new.2); XCTAssertFalse(new.2.contains("@"), new.2)
        XCTAssertEqual(GroupKind.of(applicationID: new.0, runtime: nil), .developer)
        let node = Sampler.application(executable: "/Users/me/.nvm/versions/node/v24.22.1/bin/node", identity: identity, name: "node")
        XCTAssertEqual(node.0, "executable:/Users/me/.nvm/versions/node/*/bin/node"); XCTAssertEqual(node.1, "node")
        let plain = Sampler.application(executable: "/usr/libexec/trustd", identity: identity, name: "trustd")
        XCTAssertEqual(plain.2, "Exact executable path; no parent inference")
        XCTAssertEqual(Sampler.application(executable: "", identity: identity, name: "x").0, "process:" + identity.id)
    }

    func testSettingsMigrationWidensExclusionsAndKeepsTheNewestName() {
        let node = "executable:/Users/me/.nvm/versions/node/", stable = node + "*/bin/node"
        var settings = HistorySettings(retention: .week)
        settings.excludedApplications = [node + "v22.0.0/bin/node", "bundle:/Applications/Safari.app"]
        settings.aliases = [node + "v9.9.0/bin/node": "Old", node + "v24.22.1/bin/node": "New", "app:" + node + "v22.0.0/bin/node": "Prefixed", "/Users/me/work/1.2.3": "Project"]
        let migrated = ExclusionMigration.settings(settings)
        XCTAssertEqual(migrated.excludedApplications, [stable, "bundle:/Applications/Safari.app"])
        XCTAssertEqual(migrated.aliases, [stable: "New", "app:" + stable: "Prefixed", "/Users/me/work/1.2.3": "Project"], "Numeric order; project paths are not applications")
        XCTAssertEqual(ExclusionMigration.settings(migrated), migrated)
        // IDs with different numbers of versions still have one order, whatever order they are read in.
        let mixed = ["executable:/a/1.0/2.0/tool", "executable:/b/1.0/tool", "executable:/c/1.0/1.0/tool"]
        XCTAssertEqual(ExclusionMigration.oldestFirst(mixed), [mixed[1], mixed[2], mixed[0]]); XCTAssertEqual(ExclusionMigration.oldestFirst(mixed.reversed()), [mixed[1], mixed[2], mixed[0]])
        settings.aliases = [node + "v24.22.1/bin/node": "Version", stable: "Kept"]
        XCTAssertEqual(ExclusionMigration.settings(settings).aliases, [stable: "Kept"])
    }

    func testAnExclusionOfTheToolRemovesRowsSavedUnderItsOldVersions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amid-owned-identity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = EphemeralHistoryKeyProvider(), store = HistoryStore(directory: dir, keyProvider: provider)
        let start = Date().addingTimeInterval(-300), old = "executable:/Users/me/.nvm/versions/node/v22.0.0/bin/node"
        await store.updateSettings(.init(retention: .week), now: start)
        var sample = Snapshot(timestamp: start, processes: [
            ProcessSample(identity: identity, executable: "/x", name: "node", cpuPercent: 50, memoryBytes: 1, applicationID: old, applicationName: "node", groupingReason: "fixture")
        ], cadence: 5, expectedCadence: 5, availability: .available)
        sample.system.cpuPercent = 1
        await store.ingest(sample); await store.flush()
        let before = await store.entities(); XCTAssertTrue(before.contains { $0.id == "app:" + old })
        await store.updateSettings(.init(retention: .week, excludedApplications: ["executable:/Users/me/.nvm/versions/node/*/bin/node"]), now: start)
        let reloaded = HistoryStore(directory: dir, keyProvider: provider); await reloaded.load()
        let after = await reloaded.entities(), metadata = await reloaded.metadata()
        XCTAssertNil(metadata.error); XCTAssertFalse(after.contains { $0.id.hasPrefix("app:") }, "\(after)")
    }

    func testTheNewestVersionNamesAToolThatChangedItsLayout() {
        let tool = "/Users/me/.local/share/claude/versions/"
        var settings = HistorySettings()
        settings.aliases = ["executable:" + tool + "2.1.332": "Old", "bundle:" + tool + "bundles/2.1.358@abc/claude.app": "New"]
        XCTAssertEqual(ExclusionMigration.settings(settings).aliases, ["executable:" + tool + "*": "New"])
        // Every version folder counts, so one in a parent folder doesn't hide the tool's own.
        let disk = "executable:/Volumes/2.0/Cellar/node/"
        settings.aliases = [disk + "9.9.0/bin/node": "Old", disk + "24.1.0/bin/node": "New"]
        XCTAssertEqual(ExclusionMigration.settings(settings).aliases, ["executable:/Volumes/*/Cellar/node/*/bin/node": "New"])
    }

    func testAFolderNamedLikeAVersionAboveTheToolChangesNothing() {
        let tool = "/Volumes/2.0/share/claude/versions/"
        let plain = ApplicationIdentity.canonical("executable:" + tool + "2.1.332")
        XCTAssertEqual(plain, ApplicationIdentity.canonical("bundle:" + tool + "bundles/2.1.358@abc/claude.app"), "Both layouts stay one tool")
        XCTAssertEqual(ApplicationIdentity.canonical(plain), plain)
    }
}

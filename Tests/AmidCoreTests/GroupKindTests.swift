import XCTest
@testable import AmidCore

final class GroupKindTests: XCTestCase {
    func testKindsFollowGroupingEvidence() {
        XCTAssertEqual(GroupKind.of(applicationID: "bundle:/Applications/Safari.app", runtime: nil), .app)
        XCTAssertEqual(GroupKind.of(applicationID: "bundle:/Users/me/Applications/Tool.app", runtime: nil), .app)
        XCTAssertEqual(GroupKind.of(applicationID: "bundle:/System/Library/CoreServices/Finder.app", runtime: nil), .system)
        XCTAssertEqual(GroupKind.of(applicationID: "bundle:/System/Applications/Mail.app", runtime: nil), .app)
        XCTAssertEqual(GroupKind.of(applicationID: "bundle:/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", runtime: nil), .app)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/usr/libexec/trustd", runtime: nil), .system)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent", runtime: nil), .system)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/opt/homebrew/bin/node", runtime: "Node.js"), .developer)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/usr/bin/python3", runtime: "Python"), .developer, "A recognized runtime is a developer tool wherever it lives")
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/opt/homebrew/bin/redis-server", runtime: nil), .developer)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/Users/me/.local/bin/tool", runtime: nil), .developer)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/Users/me/Library/Application Support/Vendor/helper", runtime: nil), .background)
        XCTAssertEqual(GroupKind.of(applicationID: "executable:/Library/PrivilegedHelperTools/com.vendor.helper", runtime: nil), .background)
        XCTAssertEqual(GroupKind.of(applicationID: "process:boot:501:7:1:0", runtime: nil), .background)
        XCTAssertEqual(GroupKind.of(applicationID: "simruntime:iOS 27.2.simruntime", runtime: nil), .developer)
    }
    func testSimulatorRuntimeAndVersionedExecutablesGetReadableGroups() {
        let identity = ProcessIdentity(bootID: "b", pid: 7, uid: 501, startSeconds: 1, startMicroseconds: 0)
        let runtime = "/private/var/run/com.apple.security.cryptexd/mnt/x/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot"
        let news = Sampler.application(executable: runtime + "/Applications/News.app/News", identity: identity, name: "News")
        let daemon = Sampler.application(executable: runtime + "/usr/libexec/locationd", identity: identity, name: "locationd")
        XCTAssertEqual(news.0, daemon.0, "Every process in one Simulator runtime shares a group")
        XCTAssertEqual(news.0, "simruntime:iOS 27.2.simruntime", "Keyed by the runtime, not its per-boot mount path")
        XCTAssertEqual(news.1, "iOS 27.2 Simulator")
        let remounted = Sampler.application(executable: runtime.replacingOccurrences(of: "/mnt/x/", with: "/mnt/other/") + "/usr/libexec/locationd", identity: identity, name: "locationd")
        XCTAssertEqual(remounted.0, news.0)
        XCTAssertEqual(Sampler.application(executable: "/Users/me/.local/share/claude/versions/2.1.332", identity: identity, name: "2.1.332").1, "claude 2.1.332")
        XCTAssertEqual(Sampler.runtime("/Users/me/.local/share/claude/versions/2.1.332"), "Claude Code CLI")
        XCTAssertEqual(Sampler.application(executable: "/opt/homebrew/bin/python3.12", identity: identity, name: "python3.12").1, "python3.12", "Only an all-numeric name is a version")
        XCTAssertEqual(Sampler.application(executable: "/usr/libexec/trustd", identity: identity, name: "trustd").1, "trustd")
        XCTAssertEqual(Sampler.application(executable: "/Applications/Safari.app/Contents/MacOS/Safari", identity: identity, name: "Safari").0, "bundle:/Applications/Safari.app")
    }
}

final class ExclusionMigrationTests: XCTestCase {
    func testSimulatorAppExclusionWidensToItsRuntimeAndOthersStay() {
        let root = "/private/var/run/mnt/x/Profiles/Runtimes/iOS 27.2.simruntime"
        let child = "bundle:" + root + "/Contents/Resources/RuntimeRoot/Applications/News.app"
        let daemon = "executable:" + root + "/Contents/Resources/RuntimeRoot/usr/libexec/locationd"
        let migrated = ExclusionMigration.applications([child, daemon, "bundle:/Applications/Safari.app", "executable:/usr/libexec/trustd"])
        XCTAssertEqual(migrated, ["simruntime:iOS 27.2.simruntime", "bundle:/Applications/Safari.app", "executable:/usr/libexec/trustd"],
                       "Legacy runtime IDs are replaced, so including the runtime later is not undone on relaunch")
        XCTAssertEqual(ExclusionMigration.applications(["bundle:" + root]), ["simruntime:iOS 27.2.simruntime"], "The runtime's own path ID migrates too")
        // Include again, relaunch: nothing re-excludes it.
        var settings = migrated; settings.remove("simruntime:iOS 27.2.simruntime")
        XCTAssertEqual(ExclusionMigration.applications(settings), settings)
        XCTAssertEqual(ExclusionMigration.applications(["simruntime:iOS 27.2.simruntime"]), ["simruntime:iOS 27.2.simruntime"], "Already migrated")
        // The new ID really is what the sampler assigns to that child process.
        let identity = ProcessIdentity(bootID: "b", pid: 7, uid: 501, startSeconds: 1, startMicroseconds: 0)
        XCTAssertEqual(Sampler.application(executable: root + "/Contents/Resources/RuntimeRoot/Applications/News.app/News", identity: identity, name: "News").0, "simruntime:iOS 27.2.simruntime")
    }
    func testClaudeLabelRequiresTheExactVersionLayout() {
        XCTAssertEqual(Sampler.runtime("/Users/me/.local/share/claude/versions/2.1.333"), "Claude Code CLI")
        XCTAssertEqual(Sampler.runtime("/Users/me/.local/share/claude/versions/2.1.333/bin/python3"), "Python", "A nested runtime keeps its own label")
        XCTAssertNil(Sampler.runtime("/Users/me/claude/versions/latest"))
    }
}

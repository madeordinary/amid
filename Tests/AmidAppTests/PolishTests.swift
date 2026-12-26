import XCTest
import AppKit
@testable import AmidCore
@testable import AmidApp

@MainActor
final class PolishTests: XCTestCase {
    private func point(_ minute: Double, resolution: Double = 60, cpu: Double? = 10) -> HistoryAggregate {
        var value = HistoryAggregate(entityID: "system", name: "System", start: Date(timeIntervalSince1970: 1_800_000_000 + minute * 60), resolution: resolution)
        value.cpu.add(cpu, seconds: resolution, held: 0); return value
    }
    func testNoLineIsDrawnOverTimeNobodyMeasured() {
        let runs = HistoryRun.points([point(0), point(1), point(2, cpu: nil), point(3), point(4), point(30)], metric: \.cpu)
        XCTAssertEqual(runs.map(\.run), [0, 0, 1, 1, 2], "A missing reading breaks the line as a missing minute does")
        XCTAssertEqual(runs.map(\.alone), [false, false, false, false, true], "One reading has no line, so it is drawn as a mark")
        // Hourly rows turn into minute rows without a break.
        XCTAssertEqual(HistoryRun.points([point(0, resolution: 3600), point(60, resolution: 3600), point(120), point(121)], metric: \.cpu).map(\.run), [0, 0, 0, 0])
        XCTAssertEqual(HistoryRun.points([point(0, resolution: 3600), point(180, resolution: 3600)], metric: \.cpu).map(\.run), [0, 1])
        XCTAssertTrue(HistoryRun.points([], metric: \.cpu).isEmpty)
    }
    func testOnlyRunningAppsHaveTheirOwnIcon() throws {
        let icons = AppIcons()
        XCTAssertNil(icons.image(for: "executable:/opt/homebrew/bin/node")); XCTAssertNil(icons.image(for: "bundle:/Applications/Not Running.app"))
        let finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.bundleURL?.path)
        let fresh = AppIcons(), image = try XCTUnwrap(fresh.image(for: ApplicationIdentity.canonical("bundle:" + finder)))
        XCTAssertEqual(image.size, NSSize(width: 20, height: 20)); XCTAssertEqual(image.representations.map(\.pixelsWide), [40])
        XCTAssertEqual(AppIcons.key("bundle:/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"), AppIcons.key("bundle:/System/Cryptexes/App/System/Applications/Safari.app"))
    }
    func testMemoryKeepsOneUnitNearAGigabyte() {
        XCTAssertEqual(bytes(999 << 20), "999 MB"); XCTAssertEqual(bytes(1003 << 20), "0.98 GB"); XCTAssertEqual(bytes(1 << 30), "1 GB")
    }
    func testFindIsOfferedWhereThereIsSomethingToSearch() {
        XCTAssertEqual(Destination.allCases.filter(\.hasSearch), [.agents, .applications, .projects, .ports])
        let model = AppModel(store: nil, arguments: ["Amid"]); let before = model.searchRequest
        model.requestSearch(); model.requestSearch(); XCTAssertEqual(model.searchRequest, before + 2)
    }
    func testHeatIsSaidInWords() {
        XCTAssertEqual(["Nominal", "Critical", "Unknown"].map(heatText), ["Temperature is normal", "Too hot, and macOS is slowing it down", "Temperature not reported"])
    }
    func testAPortSaysWhoCanReachIt() {
        XCTAssertEqual(["Loopback", "All interfaces", "Interface"].map(portReach), ["this Mac only", "your network too", "one network address"])
    }
}

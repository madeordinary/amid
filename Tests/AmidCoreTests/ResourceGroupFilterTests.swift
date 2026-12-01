import XCTest
@testable import AmidCore

/// Filtering precomputed groups must equal regrouping the permitted processes.
final class ResourceGroupFilterTests: XCTestCase {
    func testFilteredGroupsEqualRegroupedPermittedProcesses() {
        func process(_ pid: Int32, app: String, project: String?, cpu: Double) -> ProcessSample {
            ProcessSample(identity: .init(bootID: "b", pid: pid, uid: 501, startSeconds: 1, startMicroseconds: 0), executable: "/\(app)", name: app,
                          cpuPercent: cpu, memoryBytes: UInt64(pid) * 10, memoryMethod: .footprint, projectPath: project,
                          applicationID: app, applicationName: app, groupingReason: "test")
        }
        let snapshot = Snapshot(timestamp: Date(), processes: [
            process(1, app: "editor", project: "/work/a", cpu: 1), process(2, app: "editor", project: "/work/secret", cpu: 2),
            process(3, app: "node", project: "/work/a", cpu: 3), process(4, app: "node", project: "/work/b", cpu: 4),
            process(5, app: "private", project: "/work/b", cpu: 5), process(6, app: "private", project: nil, cpu: 6),
            process(7, app: "shell", project: nil, cpu: 7)
        ], availability: .available)
        let excludedApps: Set<String> = ["private"], excludedProjects: Set<String> = ["/work/secret"]
        let (apps, projects) = HistoryStore.permitted(applications: ResourceGroup.applications(snapshot), projects: ResourceGroup.projects(snapshot),
                                                      excludedApplications: excludedApps, excludedProjects: excludedProjects)
        var permittedSnapshot = snapshot
        permittedSnapshot.processes = snapshot.processes.filter { !excludedApps.contains($0.applicationID) && !($0.projectPath.map { excludedProjects.contains($0) } ?? false) }
        func shape(_ groups: [ResourceGroup]) -> [String: [Int32]] { Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.processes.map(\.identity.pid).sorted()) }) }
        XCTAssertEqual(shape(apps), shape(ResourceGroup.applications(permittedSnapshot)))
        XCTAssertEqual(shape(projects), shape(ResourceGroup.projects(permittedSnapshot)))
        XCTAssertNil(shape(apps)["private"]); XCTAssertNil(shape(projects)["/work/secret"])
        XCTAssertEqual(shape(apps)["editor"], [1], "An app loses its process in an excluded project")
        XCTAssertEqual(shape(projects)["/work/b"], [4], "A project loses the excluded app's process")
    }
}

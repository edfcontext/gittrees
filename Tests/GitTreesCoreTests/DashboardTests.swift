import Foundation
import Testing
@testable import GitTreesCore

@Suite(
    "Repository dashboard",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct DashboardTests {
    @Test func cleanRepositoryScanCompletesWithNoDirtyOrUnmergedWorktrees() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }

        let scan = try await fixture.client.dashboardRepositories(at: [fixture.repository])
        #expect(scan.issues.isEmpty)
        #expect(scan.repositories.map(\.path) == [fixture.repository])
        #expect(scan.repositories.flatMap(\.dirty).isEmpty)
        #expect(scan.repositories.flatMap(\.unmerged).isEmpty)
    }

    @Test func linkedWorktreeChangesAndMergeAreTrackedIndependently() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let linked = fixture.root.appendingPathComponent("linked")
        try await fixture.git(["worktree", "add", "-b", "topic", linked.path])
        try await fixture.git(["commit", "--allow-empty", "-m", "topic commit"], in: linked)
        try fixture.write("new file", to: "untracked.txt", in: linked)

        let before = try await fixture.client.dashboardRepository(at: fixture.repository)
        #expect(before.issues.isEmpty)
        #expect(before.lastActivity != nil)
        #expect(before.dirty == ["topic"])
        #expect(before.unmerged == ["topic"])

        try await fixture.git(["merge", "--ff-only", "topic"])
        let after = try await fixture.client.dashboardRepository(at: fixture.repository)
        #expect(after.dirty == ["topic"])
        #expect(after.unmerged.isEmpty)
    }

    @Test func unavailableWorktreeStillReportsUnmergedCommits() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let linked = fixture.root.appendingPathComponent("missing-checkout")
        try await fixture.git(["worktree", "add", "-b", "topic", linked.path])
        try await fixture.git(["commit", "--allow-empty", "-m", "topic commit"], in: linked)
        try FileManager.default.removeItem(at: linked)

        let scan = try await fixture.client.dashboardRepositories(at: [fixture.repository])
        #expect(scan.issues == ["\(fixture.repository.path): topic is unavailable."])
        #expect(scan.repositories.map(\.path) == [fixture.repository])
        #expect(scan.repositories.flatMap(\.dirty).isEmpty)
        #expect(scan.repositories.flatMap(\.unmerged) == ["topic"])
    }

    @Test func failedRepositoryScanRetainsResultsFromOtherRepositories() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let unavailable = fixture.root.appendingPathComponent("unavailable-repository")
        try fixture.write("updated\n", to: "README.md")

        let scan = try await fixture.client.dashboardRepositories(at: [unavailable, fixture.repository])
        #expect(scan.issues.count == 1)
        #expect(scan.issues.first?.hasPrefix("\(unavailable.path): ") == true)
        #expect(scan.repositories.map(\.path) == [fixture.repository])
        #expect(scan.repositories.flatMap(\.dirty) == ["main"])
        #expect(scan.repositories.flatMap(\.unmerged).isEmpty)
    }
}

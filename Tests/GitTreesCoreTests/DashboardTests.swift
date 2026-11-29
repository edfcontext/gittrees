import Foundation
import Testing
@testable import GitTreesCore

@Suite(
    "Repository dashboard",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct DashboardTests {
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

        let summary = try await fixture.client.dashboardRepository(at: fixture.repository)
        #expect(summary.issues == ["topic is unavailable."])
        #expect(summary.dirty.isEmpty)
        #expect(summary.unmerged == ["topic"])
    }
}

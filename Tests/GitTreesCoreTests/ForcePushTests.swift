import Foundation
import Testing
@testable import GitTreesCore

@MainActor
@Suite("Force push with a reviewed lease",
       .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath)))
struct ForcePushTests {
    @Test("fetching after review cannot advance the lease",
          arguments: ["no", "only"])
    func fetchCannotChangeLease(submoduleMode: String) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let remote = fixture.root.appendingPathComponent("server.git")
        let other = fixture.root.appendingPathComponent("colleague")
        try await fixture.git(["init", "--bare", "--initial-branch=main", remote.path], in: work)
        try await fixture.git(["remote", "add", "origin", remote.path], in: work)
        try await fixture.git(["config", "push.default", "simple"], in: work)
        try await fixture.git(["push", "--recurse-submodules=no", "-u", "origin", "main"], in: work)
        try await fixture.git(["branch", "another"], in: work)
        try await fixture.git(["push", "--recurse-submodules=no", "origin", "another"], in: work)
        try await fixture.git(["clone", remote.path, other.path], in: work)
        let original = try await fixture.git(["rev-parse", "HEAD"], in: work)
        try await fixture.git(["commit", "--amend", "-qm", "rewritten"], in: work)
        try await fixture.fullRefresh()

        let selected = try #require(fixture.service.selectedWorktree)
        let prepared = await fixture.service.prepareForcePush(for: selected)
        let plan = try #require(prepared)
        #expect(plan.destinationName == "origin/main")
        #expect(plan.expectedCommit == original)
        #expect(plan.expectedSubject == "initial")

        try await fixture.git(["-c", "user.name=Colleague", "-c", "user.email=c@example.com",
                               "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "colleague"], in: other)
        try await fixture.git(["push", "--recurse-submodules=no"], in: other)
        let incoming = try await fixture.git(["rev-parse", "HEAD"], in: other)
        try await fixture.git(["fetch", "origin"], in: work)
        try await fixture.git(["config", "push.recurseSubmodules", submoduleMode], in: work)
        #expect(try await fixture.git(["rev-parse", "origin/main"], in: work) == incoming)

        await fixture.service.forcePush(plan)
        #expect(fixture.service.lastError?.title == "Force Push Failed")
        #expect(try await fixture.git(["rev-parse", "refs/heads/main"], in: remote) == incoming)

        let refreshed = try #require(fixture.service.selectedWorktree)
        let preparedAgain = await fixture.service.prepareForcePush(for: refreshed)
        let updated = try #require(preparedAgain)
        #expect(updated.expectedCommit == incoming)
        await fixture.service.forcePush(updated)
        let rewritten = try await fixture.git(["rev-parse", "HEAD"], in: work)
        #expect(try await fixture.git(["rev-parse", "refs/heads/main"], in: remote) == rewritten)
        #expect(try await fixture.git(["rev-parse", "refs/heads/another"], in: remote) == original)
    }
}

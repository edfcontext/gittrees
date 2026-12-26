import Foundation
import Testing
@testable import GitTreesCore

@MainActor
@Suite("Push a selected branch",
       .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath)))
struct PushTests {
    @Test("ordinary Push updates only the selected branch's upstream",
          arguments: ["matching", "custom refspecs"])
    func pushesOnlySelectedBranch(configuration: String) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let server = try await addRemote("origin", to: fixture)
        let upstream = configuration == "matching" ? "main" : "published"
        try await fixture.git(["push", "-u", "origin", "refs/heads/main:refs/heads/\(upstream)"], in: work)
        try await fixture.git(["switch", "-qc", "topic"], in: work)
        try await fixture.git(["push", "origin", "refs/heads/topic:refs/heads/topic"], in: work)
        let topicBefore = try await fixture.git(["rev-parse", "refs/heads/topic"], in: server)
        try await fixture.git(["commit", "--allow-empty", "-qm", "local topic change"], in: work)
        try await fixture.git(["switch", "-q", "main"], in: work)
        try await fixture.git(["commit", "--allow-empty", "-qm", "local main change"], in: work)
        let main = try await fixture.git(["rev-parse", "refs/heads/main"], in: work)

        if configuration == "matching" {
            try await fixture.git(["config", "push.default", "matching"], in: work)
        } else {
            try await fixture.git(["config", "--add", "remote.origin.push", "refs/heads/main:refs/heads/custom"], in: work)
            try await fixture.git(["config", "--add", "remote.origin.push", "refs/heads/topic:refs/heads/topic"], in: work)
        }
        try await fixture.fullRefresh()
        fixture.service.selectedRemote = "origin"
        await fixture.service.push()

        #expect(fixture.service.lastError == nil)
        #expect(try await fixture.git(["rev-parse", "refs/heads/\(upstream)"], in: server) == main)
        #expect(try await fixture.git(["rev-parse", "refs/heads/topic"], in: server) == topicBefore)
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)", "refs/heads"], in: server)
                == ["refs/heads/\(upstream)", "refs/heads/topic"].sorted().joined(separator: "\n"))
    }

    @Test("the preferred remote overrides Git's push remote and keeps the branch's upstream")
    func preservesRemoteSelection() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let upstream = try await addRemote("upstream", to: fixture)
        let fork = try await addRemote("fork", to: fixture)
        try await fixture.git(["push", "-u", "upstream", "refs/heads/main:refs/heads/published"], in: work)
        try await fixture.git(["config", "branch.main.pushRemote", "fork"], in: work)
        try await fixture.git(["commit", "--allow-empty", "-qm", "local main change"], in: work)
        let main = try await fixture.git(["rev-parse", "HEAD"], in: work)
        try await fixture.fullRefresh()

        fixture.service.selectedRemote = "upstream"
        await fixture.service.push()
        #expect(fixture.service.lastError == nil)
        #expect(try await fixture.git(["rev-parse", "refs/heads/published"], in: upstream) == main)
        #expect(try await fixture.git(["for-each-ref", "refs/heads"], in: fork).isEmpty)

        fixture.service.selectedRemote = nil
        await fixture.service.push()
        #expect(fixture.service.lastError == nil)
        #expect(try await fixture.git(["rev-parse", "refs/heads/main"], in: fork) == main)
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)", "refs/heads"], in: fork)
                == "refs/heads/main")
        #expect(try await fixture.git(["rev-parse", "--symbolic-full-name", "@{upstream}"], in: work)
                == "refs/remotes/upstream/published")
    }

    @Test("initial publication sets upstream on the chosen remote using the selected branch name")
    func publishesAndSetsUpstream() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let server = try await addRemote("fork", to: fixture)
        try await fixture.git(["config", "remote.fork.push", "refs/heads/main:refs/heads/custom"], in: fixture.work)
        try await fixture.fullRefresh()
        fixture.service.selectedRemote = "fork"
        try #require(fixture.service.selectedBranchNeedsUpstream)
        await fixture.service.push(setUpstream: true)

        #expect(fixture.service.lastError == nil)
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)", "refs/heads"], in: server)
                == "refs/heads/main")
        #expect(try await fixture.git(["rev-parse", "--symbolic-full-name", "@{upstream}"], in: fixture.work)
                == "refs/remotes/fork/main")
    }

    @Test("Push refuses detached HEAD and stale worktree selections",
          arguments: [["switch", "--detach"], ["switch", "-c", "topic"]])
    func refusesChangedSelection(checkout: [String]) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let server = try await addRemote("origin", to: fixture)
        try await fixture.git(["config", "remote.origin.push", "refs/heads/main:refs/heads/main"], in: fixture.work)
        try await fixture.fullRefresh()
        fixture.service.selectedRemote = "origin"
        try await fixture.git(checkout, in: fixture.work)
        try await fixture.git(["commit", "--allow-empty", "-qm", "different checkout"], in: fixture.work)
        await fixture.service.push()

        #expect(fixture.service.lastError?.title == "Push Failed")
        #expect(try await fixture.git(["for-each-ref", "refs/heads"], in: server).isEmpty)
    }

    private func addRemote(_ name: String, to fixture: MergeTests.Fixture) async throws -> URL {
        let server = fixture.root.appendingPathComponent("\(name).git")
        try await fixture.git(["init", "--quiet", "--bare", server.path], in: fixture.work)
        try await fixture.git(["remote", "add", name, server.path], in: fixture.work)
        return server
    }
}

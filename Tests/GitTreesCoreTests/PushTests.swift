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

        let selected = try #require(fixture.service.selectedWorktree)
        let force = await fixture.service.prepareForcePush(for: selected)
        #expect(force?.destinationName == "origin/\(upstream)")
        #expect(force?.expectedCommit == main)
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

    @Test("publication respects an upstream outside the fetch refspec")
    func narrowFetch() async throws {
        let f = try await MergeTests.Fixture()
        defer { f.cleanUp() }
        let origin = try await addRemote("origin", to: f)
        let upstream = try await addRemote("upstream", to: f)
        try await f.git(["push", "-u", "upstream", "main:published"], in: f.work)
        try await f.git(["config", "remote.upstream.fetch", "+refs/heads/x:refs/remotes/upstream/x"], in: f.work)
        try await f.git(["commit", "--allow-empty", "-qm", "next"], in: f.work)
        let tip = try await f.git(["rev-parse", "HEAD"], in: f.work)
        try await f.fullRefresh()
        await f.service.push(setUpstream: true)
        #expect(f.service.lastError == nil)
        #expect(try await f.git(["rev-parse", "published"], in: upstream) == tip)
        #expect(try await f.git(["for-each-ref", "refs/heads"], in: origin).isEmpty)
        #expect(try await f.git(["config", "branch.main.remote"], in: f.work) == "upstream")
        #expect(try await f.git(["config", "branch.main.merge"], in: f.work) == "refs/heads/published")
    }

    @Test("initial publication uses live push defaults", arguments: ["remote.pushDefault", "branch.main.pushRemote"])
    func automaticPublication(key: String) async throws {
        let f = try await MergeTests.Fixture()
        defer { f.cleanUp() }
        let origin = try await addRemote("origin", to: f)
        _ = try await addRemote("fork", to: f)
        try await f.fullRefresh()
        try await f.git(["config", "remote.pushDefault", "origin"], in: f.work)
        try await f.git(["config", key, "fork"], in: f.work)
        await f.service.push()
        #expect(f.service.lastError == nil)
        #expect(try await f.git(["config", "branch.main.remote"], in: f.work) == "fork")
        #expect(try await f.git(["for-each-ref", "refs/heads"], in: origin).isEmpty)
    }

    @Test("remote details show all effective push URLs separately from fetch")
    func multipleEndpoints() async throws {
        let f = try await MergeTests.Fixture()
        defer { f.cleanUp() }
        let origin = try await addRemote("origin", to: f)
        let a = try await addRemote("a", to: f)
        let b = try await addRemote("b", to: f)
        for url in [a, b] {
            try await f.git(["remote", "set-url", "--add", "--push", "origin", url.path], in: f.work)
        }
        try await f.fullRefresh()
        let remote = try #require(f.service.remotes.first { $0.name == "origin" })
        #expect(remote.fetchURL == origin.path)
        #expect(remote.pushURLs == [a.path, b.path])
        #expect(remote.endpointSummary.contains(a.path))
        #expect(remote.endpointSummary.contains(b.path))
    }

    @Test("ordinary Push updates the selected branch with submodule-only configuration")
    func pushesBranchWithSubmoduleOnlyConfiguration() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let server = try await addRemote("origin", to: fixture)
        try await fixture.git(["push", "--recurse-submodules=no", "-u", "origin", "main:published"], in: work)
        try await fixture.git(["commit", "--allow-empty", "-qm", "local change"], in: work)
        let tip = try await fixture.git(["rev-parse", "HEAD"], in: work)
        try await fixture.git(["config", "push.recurseSubmodules", "only"], in: work)
        try await fixture.fullRefresh()

        await fixture.service.push()

        #expect(fixture.service.lastError == nil)
        #expect(try await fixture.git(["rev-parse", "refs/heads/published"], in: server) == tip)
        #expect(try await fixture.git(["config", "push.recurseSubmodules"], in: work) == "only")
    }

    @Test("push preserves Git's check for unpublished submodule commits",
          arguments: ["check", "only"], [false, true])
    func checksSubmodules(mode: String, force: Bool) async throws {
        let f = try await MergeTests.Fixture()
        defer { f.cleanUp() }
        let server = try await addRemote("origin", to: f)
        let childServer = try await addRemote("child-source", to: f)
        try await f.git(["push", "--recurse-submodules=no", "-u", "origin", "main"], in: f.work)
        try await f.git(["push", "--recurse-submodules=no", "child-source", "main"], in: f.work)
        let previous = try await f.git(["rev-parse", "main"], in: server)
        try await f.git(["-c", "protocol.file.allow=always", "submodule", "add", "-b", "main",
                         childServer.path, "child"], in: f.work)
        try await f.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                         "commit", "--allow-empty", "-qm", "unpublished"], in: f.work.appendingPathComponent("child"))
        try await f.git(["commit", "-qam", "add child"], in: f.work)
        try await f.git(["config", "push.recurseSubmodules", mode], in: f.work)
        try await f.fullRefresh()
        if force {
            let selected = try #require(f.service.selectedWorktree)
            let prepared = await f.service.prepareForcePush(for: selected)
            let plan = try #require(prepared)
            await f.service.forcePush(plan)
        } else {
            await f.service.push()
        }
        #expect(f.service.lastError?.diagnosticText.contains("child") == true)
        #expect(try await f.git(["rev-parse", "main"], in: server) == previous)
        #expect(try await f.git(["rev-parse", "main"], in: childServer) == previous)
    }

    private func addRemote(_ name: String, to fixture: MergeTests.Fixture) async throws -> URL {
        let server = fixture.root.appendingPathComponent("\(name).git")
        try await fixture.git(["init", "--quiet", "--bare", server.path], in: fixture.work)
        try await fixture.git(["remote", "add", name, server.path], in: fixture.work)
        return server
    }
}

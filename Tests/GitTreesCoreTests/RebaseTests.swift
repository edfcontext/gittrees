import Foundation
import Testing
@testable import GitTreesCore

@MainActor
@Suite(
    "Rebase a branch",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct RebaseTests {
    @Test("ordinary merge and rebase refuse a branch checkout made outside the app",
          arguments: [false, true])
    func rejectsStaleCheckedOutBranch(rebase: Bool) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        try await fixture.branchAddingFile("base", named: "base.txt", contents: "base\n")
        let base = try #require(fixture.branch(named: "base"))
        let before = try await fixture.git(["rev-parse", "HEAD"], in: work)
        try await fixture.git(["switch", "-c", "elsewhere"], in: work)
        #expect(fixture.service.selectedWorktree?.branchName == "main")

        if rebase {
            await fixture.service.rebase(onto: base)
        } else {
            await fixture.service.merge(base)
        }

        #expect(fixture.service.lastError?.message.contains("checked-out branch") == true)
        #expect(try await fixture.git(["branch", "--show-current"], in: work) == "elsewhere")
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: work) == before)
        #expect(!fixture.exists("base.txt"))
    }

    @Test("rebase rewrites only the current branch onto the chosen local or remote base",
          arguments: [false, true])
    func direction(remote: Bool) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        try await fixture.branchAddingFile("base", named: "base.txt", contents: "base content\n")
        try await fixture.commitHere(contents: "local commit\n")
        let original = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        let baseHead = try await fixture.git(["rev-parse", "base"], in: fixture.work)
        try await fixture.git(["branch", "keep-original"], in: fixture.work)
        try await fixture.git(["config", "rebase.updateRefs", "true"], in: fixture.work)
        let ref = remote ? "refs/remotes/origin/base" : "refs/heads/base"
        if remote {
            try await fixture.git(["update-ref", ref, baseHead], in: fixture.work)
        }
        try await fixture.fullRefresh()
        let base = try #require(fixture.service.mergeCandidates.first { $0.refName == ref })

        #expect(fixture.service.canRebase)
        #expect(base.commitsBehindRemoteUpstream == nil)
        await fixture.service.rebase(onto: base)

        let current = try await fixture.git(["branch", "--show-current"], in: fixture.work)
        let head = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        let parent = try await fixture.git(["rev-parse", "HEAD^"], in: fixture.work)
        let unchangedBase = try await fixture.git(["rev-parse", ref], in: fixture.work)
        let unchangedOther = try await fixture.git(["rev-parse", "keep-original"], in: fixture.work)
        #expect(fixture.service.lastError == nil)
        #expect(current == "main")
        #expect(head != original)
        #expect(parent == baseHead)
        #expect(unchangedBase == baseHead)
        #expect(unchangedOther == original)
        #expect(try fixture.fileContents() == "local commit\n")
        #expect(try fixture.fileContents("base.txt") == "base content\n")
    }

    @Test("fetch and rebase uses the configured upstream and stops if it disappeared",
          arguments: [false, true])
    func fetchAndRebase(deleted: Bool) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let remote = fixture.root.appendingPathComponent("remote.git")
        try await fixture.git(["init", "--bare", remote.path], in: work)
        try await fixture.git(["remote", "add", "team", remote.path], in: work)
        try await fixture.git(["branch", "develop"], in: work)
        let localBase = try await fixture.git(["rev-parse", "develop"], in: work)
        try await fixture.git(["switch", "-c", "publish", "develop"], in: work)
        try await fixture.git(["commit", "--allow-empty", "-m", "known upstream commit"], in: work)
        let lastFetched = try await fixture.git(["rev-parse", "HEAD"], in: work)
        try await fixture.git(["push", "team", "HEAD:refs/heads/integration"], in: work)
        try await fixture.git(["branch", "--set-upstream-to=team/integration", "develop"], in: work)

        try fixture.write("from the latest upstream\n", to: "upstream.txt")
        try await fixture.git(["add", "upstream.txt"], in: work)
        try await fixture.git(["commit", "-m", "new upstream commit"], in: work)
        let latest = try await fixture.git(["rev-parse", "HEAD"], in: work)
        try await fixture.git(["push", remote.path, "HEAD:refs/heads/integration"], in: work)
        if deleted {
            try await fixture.git(["update-ref", "-d", "refs/heads/integration"], in: remote)
        }

        try await fixture.git(["switch", "main"], in: work)
        try await fixture.commitHere(contents: "topic work\n")
        let original = try await fixture.git(["rev-parse", "HEAD"], in: work)
        let base = try #require(fixture.branch(named: "develop"))
        #expect(base.commitsBehindRemoteUpstream == 1)
        #expect(base.upstreamName == "team/integration")

        await fixture.service.fetchAndRebase(ontoUpstreamOf: base)

        #expect(try await fixture.git(["branch", "--show-current"], in: work) == "main")
        #expect(try await fixture.git(["rev-parse", "develop"], in: work) == localBase)
        #expect(try fixture.fileContents() == "topic work\n")
        if deleted {
            #expect(fixture.service.lastError != nil)
            #expect(try await fixture.git(["rev-parse", "HEAD"], in: work) == original)
            #expect(try await fixture.git(["rev-parse", "team/integration"], in: work) == lastFetched)
            #expect(!fixture.exists("upstream.txt"))
        } else {
            #expect(fixture.service.lastError == nil)
            #expect(try await fixture.git(["rev-parse", "HEAD^"], in: work) == latest)
            #expect(try await fixture.git(["rev-parse", "team/integration"], in: work) == latest)
            #expect(try fixture.fileContents("upstream.txt") == "from the latest upstream\n")
        }
    }

    @Test("a conflicting rebase exposes conflicts and abort restores the original branch")
    func conflictAndAbort() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        try await fixture.branchChangingFile("base", contents: "line1\nline2\nBASE\n")
        try await fixture.commitHere(contents: "line1\nline2\nLOCAL\n")
        let original = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        let base = try #require(fixture.branch(named: "base"))

        await fixture.service.rebase(onto: base)
        try await fixture.waitUntil {
            fixture.service.mergeOperation == .rebase && !fixture.service.status.conflicts.isEmpty
        }

        #expect(fixture.service.mergeOperation == .rebase)
        #expect(fixture.service.status.conflicts.map(\.path) == ["file.txt"])
        #expect(!fixture.service.canMerge)
        #expect(!fixture.service.canRebase)
        #expect(!fixture.service.canContinueRebase)

        await fixture.service.abortMerge()
        try await fixture.waitUntil { fixture.service.mergeOperation == .none }
        let restored = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        let current = try await fixture.git(["branch", "--show-current"], in: fixture.work)
        #expect(restored == original)
        #expect(current == "main")
        #expect(try fixture.fileContents() == "line1\nline2\nLOCAL\n")
        #expect(fixture.service.mergeOperation == .none)
    }

    @Test("dirty work is preserved even if autostash is configured and displayed status is stale")
    func dirtyWork() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        try await fixture.branchAddingFile("base", named: "base.txt", contents: "base\n")
        let base = try #require(fixture.branch(named: "base"))
        let original = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        try await fixture.git(["config", "rebase.autoStash", "true"], in: fixture.work)
        try fixture.write("uncommitted work\n", to: "file.txt")

        await fixture.service.rebase(onto: base)
        try await fixture.waitUntil { !fixture.service.status.isClean }

        let head = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        #expect(head == original)
        #expect(try fixture.fileContents() == "uncommitted work\n")
        #expect(!fixture.exists("base.txt"))
        #expect(!fixture.service.canRebase)
        #expect(fixture.service.mergeOperation == .none)
    }

    @Test("detached worktrees cannot start a merge or rebase")
    func detachedWorktree() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        try await fixture.branchAddingFile("base", named: "base.txt", contents: "base\n")
        try await fixture.git(["checkout", "--detach"], in: fixture.work)
        try await fixture.fullRefresh()

        #expect(!fixture.service.canMerge)
        #expect(!fixture.service.canRebase)
    }
}

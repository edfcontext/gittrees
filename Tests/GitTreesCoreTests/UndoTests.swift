import Foundation
import Testing
@testable import GitTreesCore

/// Cover for the recovery actions: finishing a rebase, throwing local changes away, and
/// correcting or undoing the last commit.
///
/// These are the operations where a mistake costs work, so each one is driven against a
/// real repository and checked for what survives — a discarded file is back at its
/// committed content, an undone commit leaves everything staged, and a resolved rebase can
/// actually be finished rather than only abandoned.
@MainActor
@Suite(
    "Undo, discard and amend",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct UndoTests {

    @Test("a late repository load cannot replace the newly opened repository's worktrees")
    func lateRepositoryLoadIsIgnored() async throws {
        let alpha = try await MergeTests.Fixture()
        defer { alpha.cleanUp() }
        let beta = try await MergeTests.Fixture()
        defer { beta.cleanUp() }
        try await alpha.git(["branch", "-m", "alpha"], in: alpha.work)
        try await beta.git(["branch", "-m", "beta"], in: beta.work)
        let root = alpha.root.resolvingSymlinksInPath()
        let wrapper = root.appendingPathComponent("delayed-git")
        let script = """
        #!/bin/sh
        root="${0%/*}"
        if [ "$PWD" = "$root/work" ]; then
            case " $* " in
                *" worktree list "*)
                    if [ -e "$root/discovered" ]; then
                        /usr/bin/touch "$root/waiting"
                        attempts=0
                        while [ ! -e "$root/release" ] && [ "$attempts" -lt 200 ]; do
                            /bin/sleep 0.05
                            attempts=$((attempts + 1))
                        done
                    else
                        /usr/bin/touch "$root/discovered"
                    fi
                    ;;
            esac
        fi
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let defaultsName = "com.gittrees.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let preferences = PreferencesService(defaults: defaults)
        preferences.gitExecutablePath = wrapper.path
        let service = RepositoryService(preferences: preferences)
        let olderOpen = Task { await service.open(directory: alpha.work) }
        let release = root.appendingPathComponent("release")
        defer {
            try? Data().write(to: release)
            olderOpen.cancel()
        }

        try await alpha.waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("waiting").path) }
        service.closeRepository()
        await service.open(directory: beta.work)
        try Data().write(to: release)
        await olderOpen.value
        #expect(service.repository?.mainWorktreePath.resolvingSymlinksInPath().path == beta.work.resolvingSymlinksInPath().path)
        #expect(service.worktrees.map(\.branchName) == ["beta"])
        #expect(service.selectedWorktree?.branchName == "beta")
        #expect(!service.isRefreshing)
    }

    // MARK: - Rebase

    @Test("a conflicted rebase can be resolved and continued, not only aborted")
    func rebaseCanBeContinued() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        // main and feature both rewrite line 3, so replaying feature onto main conflicts.
        try await fixture.branchChangingFile("feature", contents: "line1\nline2\nFEATURE-3\n")
        try await fixture.commitHere(contents: "line1\nline2\nMAIN-3\n")
        try await fixture.git(["checkout", "--quiet", "feature"], in: fixture.work)
        try await fixture.fullRefresh()
        let main = try #require(fixture.branch(named: "main"))
        await fixture.service.rebase(onto: main)
        try await fixture.waitUntil { !fixture.service.status.conflicts.isEmpty }

        #expect(fixture.service.mergeOperation == .rebase)
        // Nothing to continue while the conflict is unresolved.
        #expect(!fixture.service.canContinueRebase)

        let change = try #require(fixture.service.status.conflicts.first)
        await fixture.service.resolveConflicts([change], keeping: .theirs)
        try await fixture.waitUntil { fixture.service.status.conflicts.isEmpty }
        #expect(fixture.service.canContinueRebase)

        await fixture.service.continueRebase()
        try await fixture.waitUntil { fixture.service.mergeOperation == .none }

        // The rebase finished rather than being thrown away.
        #expect(fixture.service.mergeOperation == .none)
        #expect(fixture.service.status.conflicts.isEmpty)
    }

    // MARK: - Discard

    @Test("continue or skip refreshes the next conflict", arguments: [false, true])
    func nextRebaseConflict(skip: Bool) async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        try fixture.write("base\n", to: "second.txt")
        try await fixture.git(["add", "second.txt"], in: work)
        try await fixture.git(["commit", "-qm", "second base file"], in: work)
        try await fixture.git(["switch", "-qc", "feature"], in: work)
        try fixture.write("feature first\n", to: "file.txt")
        try await fixture.git(["commit", "-qam", "first edit"], in: work)
        try fixture.write("feature second\n", to: "second.txt")
        try await fixture.git(["commit", "-qam", "second edit"], in: work)
        try await fixture.git(["switch", "-q", "main"], in: work)
        try fixture.write("main first\n", to: "file.txt")
        try fixture.write("main second\n", to: "second.txt")
        try await fixture.git(["commit", "-qam", "edit both on main"], in: work)
        try await fixture.git(["switch", "-q", "feature"], in: work)
        try await fixture.fullRefresh()
        await fixture.service.rebase(onto: try #require(fixture.branch(named: "main")))
        try await fixture.waitUntil { fixture.service.status.conflicts.map(\.path) == ["file.txt"] }

        if skip {
            await fixture.service.skipRebaseCommit()
        } else {
            await fixture.service.resolveConflicts(fixture.service.status.conflicts, keeping: .mine)
            try await fixture.waitUntil { fixture.service.canContinueRebase }
            await fixture.service.continueRebase()
        }
        #expect(fixture.service.status.conflicts.map(\.path) == ["second.txt"])
        #expect(!fixture.service.canContinueRebase)
    }

    @Test("discard restores both paths of a staged rename")
    func discardStagedRename() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let client = GitClient()
        try await fixture.git(["mv", "file.txt", "renamed.txt"], in: fixture.work)
        let rename = try #require(try await client.statusSummary(worktree: fixture.work).stagedChanges.first)
        #expect(rename.indexStatus == .renamed)
        await fixture.service.discardChanges([rename])
        #expect(try await client.statusSummary(worktree: fixture.work).isClean)
        #expect(try fixture.fileContents() == "line1\nline2\nline3\n")
        #expect(!FileManager.default.fileExists(atPath: fixture.work.appendingPathComponent("renamed.txt").path))
    }

    @Test("rename actions preserve a separate file recreated at the source path")
    func preserveRecreatedRenameSource() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let client = GitClient()
        try await fixture.git(["mv", "file.txt", "renamed.txt"], in: fixture.work)
        try fixture.write("separate file\n", to: "file.txt")
        try fixture.write("line1\nline2\nline3\nnew line\n", to: "renamed.txt")
        let initial = try await client.statusSummary(worktree: fixture.work)
        let rename = try #require(initial.unstagedChanges.first { $0.path == "renamed.txt" })
        await fixture.service.discardChanges([rename])
        #expect(fixture.service.lastError?.title == "Could Not Discard Changes")
        #expect(try await client.statusSummary(worktree: fixture.work) == initial)
        await fixture.service.stage([rename])
        let status = try await client.statusSummary(worktree: fixture.work)
        #expect(status.stagedChanges.map(\.path) == ["renamed.txt"])
        #expect(status.unstagedChanges.map(\.path) == ["file.txt"])
        #expect(try fixture.fileContents() == "separate file\n")
    }

    @Test("selected file operations interpret brackets literally")
    func literalFileSelection() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let client = GitClient()
        let selected = "file[1].txt"
        let neighbor = "file1.txt"
        for path in [selected, neighbor] { try fixture.write("base\n", to: path) }
        try await fixture.git(["add", "--", "."], in: work)
        try await fixture.git(["commit", "-qm", "two files"], in: work)
        for path in [selected, neighbor] { try fixture.write("changed \(path)\n", to: path) }

        try await client.stage(worktree: work, paths: [selected])
        #expect(try await client.statusSummary(worktree: work).stagedChanges.map(\.path) == [selected])
        try await client.stage(worktree: work, paths: [neighbor])
        try await client.unstage(worktree: work, paths: [selected])
        #expect(try await client.statusSummary(worktree: work).stagedChanges.map(\.path) == [neighbor])
        try await client.discardChanges(worktree: work, paths: [selected])
        #expect(try fixture.fileContents(selected) == "base\n")
        #expect(try fixture.fileContents(neighbor) == "changed \(neighbor)\n")
        #expect(try await client.statusSummary(worktree: work).stagedChanges.map(\.path) == [neighbor])
    }

    @Test("discard rejects an untracked embedded repository before changing other selected files")
    func discardEmbeddedRepository() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }
        let work = fixture.work
        let nested = work.appendingPathComponent("nested", isDirectory: true)
        try await fixture.git(["init", "-q", nested.path], in: work)
        try await fixture.git(["-c", "user.name=Test", "-c", "user.email=test@example.com",
                               "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "nested"], in: nested)
        let head = try await fixture.git(["rev-parse", "HEAD"], in: nested)
        try fixture.write("keep this edit\n", to: "file.txt")
        let changes = try await GitClient().status(worktree: work)
        try #require(changes.map(\.path).sorted() == ["file.txt", "nested/"])
        await fixture.service.discardChanges(changes)
        #expect(fixture.service.lastError?.title == "Could Not Discard Changes")
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: nested) == head)
        #expect(try fixture.fileContents() == "keep this edit\n")
    }

    @Test("discarding returns a modified file to its committed state")
    func discardModifiedFile() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("line1\nline2\nEDITED\n", to: "file.txt")
        fixture.service.refreshSelectedWorktree()
        try await fixture.waitUntil { !fixture.service.status.unstagedChanges.isEmpty }
        let change = try #require(fixture.service.status.unstagedChanges.first)

        await fixture.service.discardChanges([change])
        try await fixture.waitUntil { fixture.service.status.isClean }

        let contents = try fixture.fileContents()
        #expect(contents == "line1\nline2\nline3\n")
        #expect(fixture.service.status.isClean)
    }

    @Test("discarding a staged edit also clears it from the index")
    func discardStagedEdit() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("line1\nline2\nSTAGED\n", to: "file.txt")
        try await fixture.git(["add", "-A"], in: fixture.work)
        fixture.service.refreshSelectedWorktree()
        try await fixture.waitUntil { !fixture.service.status.stagedChanges.isEmpty }
        let change = try #require(fixture.service.status.stagedChanges.first)

        await fixture.service.discardChanges([change])
        try await fixture.waitUntil { fixture.service.status.isClean }

        let contents = try fixture.fileContents()
        #expect(contents == "line1\nline2\nline3\n")
        #expect(fixture.service.status.isClean)
    }

    @Test("discarding an untracked file removes it, because it has no committed state")
    func discardUntrackedFile() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("scratch\n", to: "scratch.txt")
        fixture.service.refreshSelectedWorktree()
        try await fixture.waitUntil {
            fixture.service.status.unstagedChanges.contains { $0.path == "scratch.txt" }
        }
        let change = try #require(
            fixture.service.status.unstagedChanges.first { $0.path == "scratch.txt" }
        )

        await fixture.service.discardChanges([change])
        // Wait on the service, not the filesystem: the file is gone before the status
        // refresh that reflects it has landed.
        try await fixture.waitUntil { fixture.service.status.isClean }

        #expect(!fixture.exists("scratch.txt"))
        #expect(fixture.service.status.isClean)
    }

    @Test("discarding a newly added, staged file removes it from the index and disk")
    func discardStagedNewFile() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("brand new\n", to: "added.txt")
        try await fixture.git(["add", "-A"], in: fixture.work)
        fixture.service.refreshSelectedWorktree()
        try await fixture.waitUntil {
            fixture.service.status.stagedChanges.contains { $0.path == "added.txt" }
        }
        let change = try #require(
            fixture.service.status.stagedChanges.first { $0.path == "added.txt" }
        )

        await fixture.service.discardChanges([change])
        try await fixture.waitUntil { fixture.service.status.isClean }

        #expect(!fixture.exists("added.txt"))
        #expect(fixture.service.status.isClean)
    }

    // MARK: - Amend and undo

    @Test("amending rewrites the last commit instead of adding one")
    func amendRewritesTheLastCommit() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        let before = try await fixture.git(["rev-list", "--count", "HEAD"], in: fixture.work)
        let committed = await fixture.service.commit(message: "corrected message", amend: true)
        try await fixture.settle()

        let after = try await fixture.git(["rev-list", "--count", "HEAD"], in: fixture.work)
        let subject = try await fixture.git(["log", "-1", "--format=%s"], in: fixture.work)
        #expect(committed)
        #expect(before == after)              // rewritten, not added to
        #expect(subject == "corrected message")
    }

    @Test("undoing the last commit keeps everything it contained staged")
    func undoKeepsTheWorkStaged() async throws {
        let fixture = try await MergeTests.Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("second commit\n", to: "added.txt")
        try await fixture.git(["add", "-A"], in: fixture.work)
        try await fixture.git(["commit", "--quiet", "--message", "second"], in: fixture.work)
        try await fixture.fullRefresh()

        await fixture.service.undoLastCommit()
        try await fixture.waitUntil { !fixture.service.status.stagedChanges.isEmpty }

        let count = try await fixture.git(["rev-list", "--count", "HEAD"], in: fixture.work)
        let staged = fixture.service.status.stagedChanges.contains { $0.path == "added.txt" }
        #expect(count == "1")                 // the commit is gone
        #expect(staged)                       // but its content is not
        #expect(fixture.exists("added.txt"))
    }
}

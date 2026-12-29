import Foundation
import Testing
@testable import GitTreesCore

/// End-to-end cover for stash → pull → re-apply, the one remote operation that is a
/// sequence with its own failure modes rather than a single command.
///
/// The safety rules are: the stash is a transport dropped only after the work is safely
/// back, a re-apply conflict is reported (not swallowed) and keeps the stash, and a clean
/// run leaves no stash behind. These drive `RepositoryService` against real clones of a
/// real bare remote, because only Git can produce the fast-forward and the conflict.
@MainActor
@Suite(
    "Stash, pull and re-apply",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct StashPullTests {

    @MainActor
    struct Fixture {
        let root: URL
        let remote: URL
        let work: URL
        let service: RepositoryService
        private let defaultsName: String
        private let defaults: UserDefaults
        private let runner = GitProcessRunner()

        init() async throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("gittrees-stashpull-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

            remote = root.appendingPathComponent("remote.git", isDirectory: true)
            work = root.appendingPathComponent("work", isDirectory: true)

            // Every stored property is set before any instance method runs.
            defaultsName = "com.gittrees.tests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: defaultsName)!
            service = RepositoryService(preferences: PreferencesService(defaults: defaults))

            try await git(["init", "--quiet", "--bare", "--initial-branch=main", remote.path], in: root)
            try await git(["clone", "--quiet", remote.path, work.path], in: root)
            // The service runs Git with the developer's real environment, so every setting
            // the pull depends on is pinned in the clone's own config, where it wins.
            try await configure(work)

            try write("line1\nline2\nline3\n", to: "file.txt")
            try await git(["add", "-A"], in: work)
            try await git(["commit", "--quiet", "--message", "initial"], in: work)
            try await git(["push", "--quiet", "--set-upstream", "origin", "main"], in: work)

            await service.open(directory: work)
            try await settle()
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: root)
        }

        /// Pushes a remote edit to `file.txt`'s third line, so `work` falls one behind.
        func pushRemoteChange(line3: String, addingFile: (path: String, contents: String)? = nil) async throws {
            let other = root.appendingPathComponent("other-\(UUID().uuidString)", isDirectory: true)
            try await git(["clone", "--quiet", remote.path, other.path], in: root)
            try await configure(other)
            try "line1\nline2\n\(line3)\n".write(
                to: other.appendingPathComponent("file.txt"),
                atomically: true,
                encoding: .utf8
            )
            if let addingFile {
                try addingFile.contents.write(to: other.appendingPathComponent(addingFile.path),
                                              atomically: true, encoding: .utf8)
                try await git(["add", "--", addingFile.path], in: other)
            }
            try await git(["commit", "--quiet", "--all", "--message", "remote change"], in: other)
            try await git(["push", "--quiet", "origin", "main"], in: other)
            // Let the worktree learn it is behind, the way the UI would after a fetch.
            try await git(["fetch", "--quiet"], in: work)
            service.refreshSelectedWorktree()
            try await settle()
        }

        private func configure(_ directory: URL) async throws {
            try await git(["config", "user.email", "tests@example.com"], in: directory)
            try await git(["config", "user.name", "GitTrees Tests"], in: directory)
            try await git(["config", "commit.gpgsign", "false"], in: directory)
            // Deterministic regardless of the developer's global pull settings.
            try await git(["config", "pull.rebase", "false"], in: directory)
        }

        func enableAutostash() async throws {
            try await git(["config", "merge.autostash", "true"], in: work)
            try await git(["config", "rebase.autostash", "true"], in: work)
        }

        func write(_ contents: String, to relativePath: String) throws {
            try contents.write(
                to: work.appendingPathComponent(relativePath),
                atomically: true,
                encoding: .utf8
            )
        }

        func localEdit(line1: String = "line1", line3: String = "line3") throws {
            try write("\(line1)\nline2\n\(line3)\n", to: "file.txt")
            service.refreshSelectedWorktree()
        }

        @discardableResult
        func git(_ arguments: [String], in directory: URL) async throws -> String {
            let result = try await runner.run(
                GitCommand(
                    arguments,
                    workingDirectory: directory,
                    environmentOverrides: [
                        "GIT_CONFIG_GLOBAL": "/dev/null",
                        "GIT_CONFIG_SYSTEM": "/dev/null"
                    ]
                )
            )
            return result.trimmedStdout
        }

        func stashCount() async throws -> Int {
            let list = try await git(["stash", "list"], in: work)
            return list.isEmpty ? 0 : list.split(separator: "\n").count
        }

        /// Commits a local edit so `work` moves ahead of its upstream.
        func commitLocal(line1: String = "line1", line3: String = "line3") async throws {
            try write("\(line1)\nline2\n\(line3)\n", to: "file.txt")
            try await git(["commit", "--quiet", "--all", "--message", "local commit"], in: work)
            service.refreshSelectedWorktree()
            try await settle()
        }

        /// Produces a real merge conflict on `file.txt`: local and remote both change line
        /// 3, then a merge pull collides. Leaves the service showing the conflict.
        func createMergeConflict() async throws {
            try await unsetPullRebase()
            try await commitLocal(line3: "LOCAL-3")
            try await pushRemoteChange(line3: "REMOTE-3")
            await service.pull(strategy: .merge)
            try await settle()
            try await waitUntil { !self.service.status.conflicts.isEmpty }
        }

        var conflictChange: FileChange? {
            service.status.conflicts.first { $0.path == "file.txt" }
        }

        /// Removes the reconcile preference, reproducing a machine where a divergent bare
        /// `git pull` would refuse with "Need to specify how to reconcile".
        func unsetPullRebase() async throws {
            _ = try? await git(["config", "--unset", "pull.rebase"], in: work)
        }

        /// Drops the current branch's upstream, as a branch created without tracking has.
        func unsetUpstream() async throws {
            _ = try? await git(["branch", "--unset-upstream"], in: work)
        }

        /// The current branch's upstream (`origin/main`), or nil when it has none.
        func upstream() async throws -> String? {
            let value = try? await git(
                ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
                in: work
            )
            return (value?.isEmpty ?? true) ? nil : value
        }

        /// A full reload so `branches`/`remoteBranches`/upstream state reflect the repo.
        func fullRefresh() async throws {
            service.refresh()
            try await Task.sleep(for: .milliseconds(60))
            try await settle()
        }

        func fileContents() throws -> String {
            try String(contentsOf: work.appendingPathComponent("file.txt"), encoding: .utf8)
        }

        func settle() async throws {
            for _ in 0..<200 where service.activeOperation != nil || service.isRefreshing {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(60))
        }

        /// Waits until an observed condition holds — for the selected-worktree status read,
        /// which lands in a task the operation does not await, so `settle()` cannot see it.
        func waitUntil(_ condition: @MainActor () -> Bool, timeoutMs: Int = 5000) async throws {
            for _ in 0..<(timeoutMs / 20) {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    @Test("explicit Stash & Pull restores a non-overlapping edit with autostash configured",
          arguments: GitClient.PullStrategy.allCases)
    func cleanReapply(strategy: GitClient.PullStrategy) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.enableAutostash()
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        // The behind count is what the commit banner reads.
        try await fixture.waitUntil { fixture.service.status.behind == 1 }
        #expect(fixture.service.status.behind == 1)
        try fixture.localEdit(line1: "LOCAL-line1")
        try await fixture.settle()

        await fixture.service.stashPullAndReapply(strategy: strategy)
        try await fixture.settle()
        try await fixture.waitUntil { fixture.service.status.behind == 0 }

        // Both changes are present: the pull brought line3, the re-apply kept line1.
        let file = try String(contentsOf: fixture.work.appendingPathComponent("file.txt"), encoding: .utf8)
        #expect(file == "LOCAL-line1\nline2\nREMOTE-line3\n")
        // A clean run drops the stash and reports success, not an error.
        #expect(try await fixture.stashCount() == 0)
        #expect(fixture.service.lastError == nil)
        #expect(fixture.service.status.conflicts.isEmpty)
        #expect(fixture.service.status.behind == 0)
    }

    @Test("explicit Stash & Pull reports re-apply conflicts and retains the stash with autostash configured",
          arguments: GitClient.PullStrategy.allCases)
    func conflictingReapply(strategy: GitClient.PullStrategy) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.enableAutostash()
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        try fixture.localEdit(line3: "LOCAL-line3")
        try await fixture.settle()

        await fixture.service.stashPullAndReapply(strategy: strategy)
        try await fixture.settle()
        try await fixture.waitUntil { !fixture.service.status.conflicts.isEmpty }

        // The conflict is surfaced, naming the file, not swallowed.
        let error = try #require(fixture.service.lastError)
        #expect(error.title == "Re-applied With Conflicts")
        #expect(error.message.contains("file.txt"))
        #expect(fixture.service.status.conflicts.map(\.path) == ["file.txt"])
        // The stash is kept so the user can recover the original after resolving.
        #expect(try await fixture.stashCount() == 1)
        // The pull itself still landed.
        #expect(fixture.service.status.behind == 0)
    }

    @Test("a file that cannot be restored is reported even alongside merge conflicts",
          arguments: [false, true])
    func incompleteReapply(textConflict: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("OLDER saved work\n", to: "older.txt")
        await fixture.service.createStash(message: "older stash", includeUntracked: true)
        let olderStash = try #require(fixture.service.stashes.first)
        try await fixture.pushRemoteChange(line3: "REMOTE-line3",
                                           addingFile: ("new.txt", "REMOTE file\n"))
        try fixture.write("LOCAL untracked file\n", to: "new.txt")
        try fixture.localEdit(line1: textConflict ? "line1" : "LOCAL-line1",
                              line3: textConflict ? "LOCAL-line3" : "line3")
        try await fixture.settle()

        await fixture.service.stashPullAndReapply()
        try await fixture.settle()

        let error = try #require(fixture.service.lastError)
        #expect(error.message.contains("new.txt") || error.detail?.contains("new.txt") == true)
        #expect(fixture.service.stashes.count == 2)
        #expect(fixture.service.status.behind == 0)
        #expect(!fixture.service.status.changes.contains { $0.path == "new.txt" })
        #expect(try String(contentsOf: fixture.work.appendingPathComponent("new.txt"),
                           encoding: .utf8) == "REMOTE file\n")
        let stash = try #require(fixture.service.stashes.first)
        let recovery = try #require(fixture.service.stashRecovery)
        #expect(recovery.stashCommit == stash.commit)
        #expect(recovery.stashCommit != olderStash.commit)
        #expect(try await fixture.git(["show", "\(stash.commit)^3:new.txt"], in: fixture.work)
            == "LOCAL untracked file")
        if textConflict {
            #expect(fixture.service.status.conflicts.map(\.path) == ["file.txt"])
        } else {
            #expect(fixture.service.status.conflicts.isEmpty)
            #expect(try fixture.fileContents() == "LOCAL-line1\nline2\nREMOTE-line3\n")
        }

        // Acknowledging the alert or hiding command output must not hide recovery.
        fixture.service.lastError = nil
        fixture.service.clearOperationOutput()
        try await fixture.fullRefresh()
        #expect(fixture.service.stashRecovery?.stashCommit == stash.commit)
        let selection = fixture.service.selectedWorktreePath
        fixture.service.selectedWorktreePath = nil
        #expect(fixture.service.stashRecovery == nil)
        fixture.service.selectedWorktreePath = selection
        #expect(fixture.service.stashRecovery?.stashCommit == stash.commit)
        fixture.service.dismissStashRecovery()
        #expect(fixture.service.stashRecovery == nil)
        #expect(try await fixture.stashCount() == 2)
    }

    @Test("manual stash apply also exposes partial restores and keeps recovery visible",
          arguments: [false, true])
    func incompleteManualApply(textConflict: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("LOCAL untracked file\n", to: "new.txt")
        try fixture.localEdit(line1: textConflict ? "line1" : "LOCAL-line1",
                              line3: textConflict ? "LOCAL-line3" : "line3")
        await fixture.service.createStash(message: "manual apply", includeUntracked: true)
        let stash = try #require(fixture.service.stashes.first)
        try await fixture.pushRemoteChange(line3: "REMOTE-line3",
                                           addingFile: ("new.txt", "REMOTE file\n"))
        await fixture.service.pull()
        await fixture.service.applyStash(stash)

        let error = try #require(fixture.service.lastError)
        #expect(error.detail?.contains("new.txt") == true)
        #expect(fixture.service.stashRecovery?.stashCommit == stash.commit)
        #expect(fixture.service.stashes.map(\.commit) == [stash.commit])
        #expect(fixture.service.status.conflicts.isEmpty == !textConflict)
        #expect(try String(contentsOf: fixture.work.appendingPathComponent("new.txt"),
                           encoding: .utf8) == "REMOTE file\n")
        #expect(try await fixture.git(["show", "\(stash.commit)^3:new.txt"], in: fixture.work)
            == "LOCAL untracked file")
    }

    @Test("manual stash apply restores the intended block when a different block already matches")
    func manualApplyWithRepeatedBlocks() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let block = "before 1\nbefore 2\nbefore 3\noriginal\nafter 1\nafter 2\nafter 3\n"
        let savedBlock = block.replacingOccurrences(of: "original", with: "saved")
        // Keep the first hunk away from the file boundary so Git can match it at an offset.
        let header = "header\n\n"
        let separator = "\nseparator\n\n"
        try fixture.write(header + block + separator + block, to: "file.txt")
        try await fixture.git(["commit", "--quiet", "--all", "--message", "add repeated blocks"], in: fixture.work)

        try fixture.write(header + savedBlock + separator + block, to: "file.txt")
        await fixture.service.createStash(message: "edit the first block", includeUntracked: false)
        let stash = try #require(fixture.service.stashes.first)
        try fixture.write(header + block + separator + savedBlock, to: "file.txt")
        try await fixture.git(["commit", "--quiet", "--all", "--message", "edit the second block"], in: fixture.work)

        await fixture.service.applyStash(stash)

        #expect(try fixture.fileContents() == header + savedBlock + separator + savedBlock)
        #expect(fixture.service.lastError == nil)
        #expect(fixture.service.stashRecovery == nil)
        #expect(fixture.service.stashes.map(\.commit) == [stash.commit])
    }

    @Test("manual stash apply reports untracked collisions and preserves the existing files",
          arguments: [true, false])
    func manualApplyWithUntrackedCollision(untrackedMatches: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let context = String(repeating: "context\n", count: 8)
        try fixture.write("line1\nline2\nline3\n" + context, to: "file.txt")
        try await fixture.git(["commit", "--quiet", "--all", "--message", "add surrounding context"], in: fixture.work)
        let tracked = "line1\nline2\nSAVED\n" + context
        let binary = Data([0, 255, 9, 42])
        let untracked = fixture.work.appendingPathComponent("untracked file.dat")
        try fixture.write(tracked, to: "file.txt")
        try binary.write(to: untracked)
        await fixture.service.createStash(message: "check saved changes", includeUntracked: true)
        let stash = try #require(fixture.service.stashes.first)

        try fixture.write(tracked + "additional local content\n", to: "file.txt")
        let currentBinary = untrackedMatches ? binary : Data([0, 255, 9, 41])
        try currentBinary.write(to: untracked)
        let originalStatus = try await fixture.git(["status", "--porcelain"], in: fixture.work)
        await fixture.service.applyStash(stash)

        #expect(fixture.service.lastOperationOutput == nil)
        #expect(fixture.service.lastError?.detail?.contains("untracked file.dat") == true)
        #expect(fixture.service.stashRecovery?.stashCommit == stash.commit)
        #expect(try fixture.fileContents() == tracked + "additional local content\n")
        #expect(try Data(contentsOf: untracked) == currentBinary)
        #expect(try await fixture.git(["status", "--porcelain"], in: fixture.work) == originalStatus)
        #expect(fixture.service.stashes.map(\.commit) == [stash.commit])
    }

    @Test("a blocked stash apply can be restored at its base without touching the source")
    func restoreBlockedStashInNewWorktree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let base = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        try fixture.localEdit(line1: "STAGED")
        try await fixture.git(["add", "file.txt"], in: fixture.work)
        try fixture.localEdit(line1: "STAGED", line3: "UNSTAGED")
        try fixture.write("saved untracked\n", to: "new.txt")
        await fixture.service.createStash(message: "restore a separate copy", includeUntracked: true)
        let stash = try #require(fixture.service.stashes.first)

        try await fixture.commitLocal(line3: "NEW HEAD")
        try fixture.localEdit(line1: "CURRENT", line3: "NEW HEAD")
        try fixture.write("current untracked\n", to: "new.txt")
        let originalHead = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        let originalStatus = try await fixture.git(["status", "--porcelain"], in: fixture.work)
        await fixture.service.applyStash(stash)
        #expect(fixture.service.stashRecovery?.stashCommit == stash.commit)

        let path = fixture.root.appendingPathComponent("restore", isDirectory: true)
        let restored = try #require(await fixture.service.restoreStashInNewWorktree(stash, at: path))
        #expect(fixture.service.selectedWorktreePath == restored.id)
        #expect(restored.branchName == nil)
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: path) == base)
        #expect(try await fixture.git(["show", ":file.txt"], in: path) == "STAGED\nline2\nline3")
        #expect(try String(contentsOf: path.appendingPathComponent("file.txt"), encoding: .utf8)
                == "STAGED\nline2\nUNSTAGED\n")
        #expect(try String(contentsOf: path.appendingPathComponent("new.txt"), encoding: .utf8)
                == "saved untracked\n")
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: fixture.work) == originalHead)
        #expect(try await fixture.git(["status", "--porcelain"], in: fixture.work) == originalStatus)
        #expect(try fixture.fileContents() == "CURRENT\nline2\nNEW HEAD\n")
        #expect(try String(contentsOf: fixture.work.appendingPathComponent("new.txt"), encoding: .utf8)
                == "current untracked\n")
        #expect(fixture.service.stashes.map(\.commit) == [stash.commit])
    }

    @Test("a missing stash is reported without promising a nonexistent saved copy")
    func missingManualStash() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let missing = Stash(selector: "stash@{0}", commit: String(repeating: "0", count: 40), message: "missing")
        await fixture.service.applyStash(missing)
        #expect(fixture.service.lastError?.title == "Could Not Apply Stash")
        #expect(fixture.service.stashRecovery == nil)
        #expect(fixture.service.stashes.isEmpty)
        #expect(fixture.service.status.isClean)
    }

    @Test("a pull that conflicts after stashing refreshes conflicts and the retained stash")
    func pullConflictAfterStashing() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try await fixture.commitLocal(line3: "LOCAL committed line3")
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        try fixture.write("UNCOMMITTED file\n", to: "local.txt")
        fixture.service.refreshSelectedWorktree()
        try await fixture.settle()

        await fixture.service.stashPullAndReapply()
        try await fixture.settle()

        #expect(fixture.service.lastError != nil)
        #expect(fixture.service.stashes.count == 1)
        #expect(fixture.service.status.conflicts.map(\.path) == ["file.txt"])
        #expect(fixture.service.mergeOperation == .merge)
        let stash = try #require(fixture.service.stashes.first)
        #expect(try await fixture.git(["show", "\(stash.commit)^3:local.txt"], in: fixture.work)
            == "UNCOMMITTED file")
    }

    @Test("with nothing to stash it is an ordinary pull that leaves no stash")
    func nothingToStash() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        // No local edit this time.
        await fixture.service.stashPullAndReapply()
        try await fixture.settle()
        try await fixture.waitUntil { fixture.service.status.behind == 0 }

        let file = try String(contentsOf: fixture.work.appendingPathComponent("file.txt"), encoding: .utf8)
        #expect(file == "line1\nline2\nREMOTE-line3\n")
        #expect(try await fixture.stashCount() == 0)
        #expect(fixture.service.lastError == nil)
        #expect(fixture.service.status.behind == 0)
    }

    // MARK: - Reconcile strategy

    @Test("plain Pull reports overlapping edits without invoking configured autostash",
          arguments: GitClient.PullStrategy.allCases)
    func pullPreservesLocalEditsWithAutostashConfigured(strategy: GitClient.PullStrategy) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.enableAutostash()
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        let originalHead = try await fixture.git(["rev-parse", "HEAD"], in: fixture.work)
        try fixture.localEdit(line1: "STAGED-line1")
        try await fixture.git(["add", "--", "file.txt"], in: fixture.work)
        try fixture.localEdit(line1: "STAGED-line1", line3: "LOCAL-line3")

        await fixture.service.pull(strategy: strategy)

        let error = try #require(fixture.service.lastError)
        #expect(error.title == "Pull Failed")
        #expect(error.diagnosticText.contains("changes"))
        #expect(fixture.service.lastOperationOutput == nil)
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: fixture.work) == originalHead)
        #expect(try await fixture.git(["show", ":file.txt"], in: fixture.work) == "STAGED-line1\nline2\nline3")
        #expect(try fixture.fileContents() == "STAGED-line1\nline2\nLOCAL-line3\n")
        #expect(try await fixture.git(["ls-files", "--unmerged"], in: fixture.work).isEmpty)
        #expect(try await fixture.stashCount() == 0)
    }

    @Test("a merge pull reconciles divergent branches even with no pull.rebase configured")
    func mergePullOnDivergenceWithoutConfig() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        // The exact machine state behind "Need to specify how to reconcile": no reconcile
        // preference set, and the branch diverged (ahead and behind).
        try await fixture.unsetPullRebase()
        try await fixture.commitLocal(line1: "LOCAL-line1")
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        try await fixture.waitUntil { fixture.service.status.behind == 1 }
        #expect(fixture.service.status.behind == 1)

        await fixture.service.pull(strategy: .merge)
        try await fixture.settle()
        try await fixture.waitUntil { fixture.service.status.behind == 0 }

        // The explicit strategy makes the pull succeed where a bare one would have refused.
        #expect(fixture.service.lastError == nil)
        #expect(fixture.service.status.behind == 0)
        #expect(try fixture.fileContents() == "LOCAL-line1\nline2\nREMOTE-line3\n")
    }

    @Test("a rebase pull preserves other local branches even with rebase.updateRefs enabled", arguments: [false, true])
    func rebasePullPreservesOtherBranches(stashChanges: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.git(["config", "rebase.updateRefs", "true"], in: fixture.work)
        try await fixture.git(["config", "rebase.backend", "merge"], in: fixture.work)
        try await fixture.commitLocal(line1: "LOCAL-line1")
        try await fixture.git(["branch", "--no-track", "retained"], in: fixture.work)
        let originalHead = try await fixture.git(["rev-parse", "refs/heads/main"], in: fixture.work)
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        let remoteHead = try await fixture.git(["rev-parse", "refs/remotes/origin/main"], in: fixture.work)

        if stashChanges {
            try fixture.localEdit(line1: "STASHED-line1")
            try await fixture.settle()
            await fixture.service.stashPullAndReapply(strategy: .rebase)
        } else {
            await fixture.service.pull(strategy: .rebase)
        }
        try await fixture.settle()

        try #require(fixture.service.lastError == nil)
        #expect(try await fixture.git(["rev-parse", "refs/heads/main^"], in: fixture.work) == remoteHead)
        #expect(try await fixture.git(["show", "refs/heads/main:file.txt"], in: fixture.work)
            == "LOCAL-line1\nline2\nREMOTE-line3")
        #expect(try await fixture.git(["rev-parse", "refs/heads/retained"], in: fixture.work) == originalHead)
        let firstLine = stashChanges ? "STASHED-line1" : "LOCAL-line1"
        #expect(try fixture.fileContents() == "\(firstLine)\nline2\nREMOTE-line3\n")
        #expect(try await fixture.stashCount() == 0)
    }

    @Test("a fast-forward-only pull refuses a divergent branch, cleanly")
    func fastForwardOnlyPullRefusesDivergence() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.unsetPullRebase()
        try await fixture.commitLocal(line1: "LOCAL-line1")
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")

        await fixture.service.pull(strategy: .fastForwardOnly)
        try await fixture.settle()

        // It fails as a reported Pull error, not a merge — and nothing was merged in.
        #expect(fixture.service.lastError?.title == "Pull Failed")
        try await fixture.waitUntil { fixture.service.status.behind == 1 }
        #expect(fixture.service.status.behind == 1)
    }

    // MARK: - Upstream configuration

    @Test("changing upstream targets the worktree from the menu and preserves its checkout")
    func changeUpstreamInLinkedWorktree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let linked = fixture.root.appendingPathComponent("linked", isDirectory: true)
        try await fixture.git(["remote", "add", "secondary", fixture.remote.path], in: fixture.work)
        try await fixture.git(["push", "origin", "HEAD:refs/heads/release"], in: fixture.work)
        try await fixture.git(["fetch", "secondary"], in: fixture.work)
        try await fixture.git(["worktree", "add", "-b", "topic", linked.path, "origin/main"], in: fixture.work)
        try await fixture.git(["branch", "--set-upstream-to=origin/main", "topic"], in: linked)
        let head = try await fixture.git(["rev-parse", "HEAD"], in: linked)
        let editedFile = linked.appendingPathComponent("file.txt")
        try "local edit\n".write(to: editedFile, atomically: true, encoding: .utf8)
        try await fixture.fullRefresh()

        let mainSelection = try #require(fixture.service.selectedWorktree)
        let worktree = try #require(fixture.service.worktrees.first { $0.branchName == "topic" })
        let upstream = try #require(fixture.service.remoteBranches.first { $0.name == "secondary/release" })
        #expect(mainSelection.id != worktree.id)
        #expect(fixture.service.branch(for: worktree)?.upstreamName == "origin/main")

        #expect(await fixture.service.changeUpstream(in: worktree, to: upstream))

        #expect(fixture.service.selectedWorktree?.id == mainSelection.id)
        #expect(fixture.service.branch(for: worktree)?.upstreamRef == upstream.refName)
        #expect(try await fixture.upstream() == "origin/main")
        #expect(try await fixture.git(["rev-parse", "--symbolic-full-name", "@{u}"], in: linked) == upstream.refName)
        #expect(try await fixture.git(["symbolic-ref", "--short", "HEAD"], in: linked) == "topic")
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: linked) == head)
        #expect(try String(contentsOf: editedFile, encoding: .utf8) == "local edit\n")
    }

    @Test("clearing tracking preserves both branches and leaves other worktrees alone", arguments: [false, true])
    func clearUpstreamInLinkedWorktree(upstreamGone: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let linked = fixture.root.appendingPathComponent("linked", isDirectory: true)
        try await fixture.git(["push", "origin", "HEAD:refs/heads/release"], in: fixture.work)
        try await fixture.git(["worktree", "add", "--track", "-b", "topic", linked.path, "origin/release"],
                              in: fixture.work)
        let head = try await fixture.git(["rev-parse", "HEAD"], in: linked)
        if upstreamGone {
            try await fixture.git(["update-ref", "-d", "refs/remotes/origin/release"], in: fixture.work)
        }
        try await fixture.fullRefresh()

        let mainSelection = try #require(fixture.service.selectedWorktree)
        let worktree = try #require(fixture.service.worktrees.first { $0.branchName == "topic" })
        let branch = try #require(fixture.service.branch(for: worktree))
        #expect(branch.upstreamName == "origin/release")
        #expect(branch.upstreamIsGone == upstreamGone)

        #expect(await fixture.service.changeUpstream(in: worktree, to: nil))

        let updated = try #require(fixture.service.branch(for: worktree))
        #expect(!updated.hasUpstream)
        #expect(fixture.service.selectedWorktree?.id == mainSelection.id)
        #expect(try await fixture.upstream() == "origin/main")
        #expect(try await fixture.git(["symbolic-ref", "--short", "HEAD"], in: linked) == "topic")
        #expect(try await fixture.git(["rev-parse", "HEAD"], in: linked) == head)
        let remoteHead = try await fixture.git(["--git-dir", fixture.remote.path, "rev-parse", "refs/heads/release"],
                                               in: fixture.root)
        #expect(remoteHead == head)
    }

    @Test("pull uses the configured server ref even when the fetch mapping excludes it")
    func narrowFetchPull() async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        try await f.pushRemoteChange(line3: "published change")
        try await f.git(["branch", "published", "main"], in: f.remote)
        try await f.git(["config", "branch.main.merge", "refs/heads/published"], in: f.work)
        try await f.git(["config", "remote.origin.fetch", "+refs/heads/main:refs/remotes/origin/main"], in: f.work)
        try await f.fullRefresh()
        await f.service.pull()
        #expect(f.service.lastError == nil)
        #expect(try f.fileContents().contains("published change"))
        #expect(try await f.git(["config", "branch.main.merge"], in: f.work) == "refs/heads/published")
    }

    @Test("pull names the preferred remote branch and preserves tracking", arguments: [false, true])
    func preferredRemote(stash: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        try await f.git(["remote", "add", "other", f.remote.path], in: f.work)
        try await f.pushRemoteChange(line3: "incoming")
        try await f.fullRefresh()
        f.service.selectedRemote = "other"
        if stash {
            try f.localEdit(line1: "mine")
            await f.service.stashPullAndReapply()
        } else {
            await f.service.pull()
        }
        #expect(f.service.lastError == nil)
        #expect(try f.fileContents().contains("incoming"))
        #expect(try await f.upstream() == "origin/main")
        #expect(try await f.stashCount() == 0)
    }

    @Test("a stale checkout cannot redirect a pull or stash", arguments: [false, true])
    func staleCheckout(stash: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanUp() }
        try await f.pushRemoteChange(line3: "incoming")
        try await f.fullRefresh()
        let before = try await f.git(["rev-parse", "HEAD"], in: f.work)
        try await f.git(["switch", "-c", "another"], in: f.work)
        try await f.git(["branch", "--set-upstream-to=origin/main"], in: f.work)
        if stash {
            try f.localEdit(line1: "mine")
            await f.service.stashPullAndReapply()
            #expect(try f.fileContents().contains("mine"))
        } else {
            await f.service.pull()
        }
        #expect(f.service.lastError != nil)
        #expect(try await f.git(["rev-parse", "HEAD"], in: f.work) == before)
        #expect(try await f.stashCount() == 0)
    }

    @Test("pulling a branch with no upstream sets tracking to the matching remote branch")
    func pullSetsUpstreamWhenMissing() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        // A branch with no tracking config but a same-named branch on the remote.
        try await fixture.unsetUpstream()
        try await fixture.fullRefresh()
        #expect(fixture.service.selectedBranchNeedsUpstream)
        #expect(try await fixture.upstream() == nil)

        try await fixture.pushRemoteChange(line3: "REMOTE-line3")

        await fixture.service.pull()
        try await fixture.settle()

        // The upstream is now set and the remote change was pulled in.
        #expect(fixture.service.lastError == nil)
        #expect(try await fixture.upstream() == "origin/main")
        #expect(try fixture.fileContents() == "line1\nline2\nREMOTE-line3\n")
    }

    @Test("pull sets the remote upstream when its short name also names a local branch", arguments: [false, true])
    func pullSetsUpstreamWithAmbiguousBranchName(stashChanges: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.unsetUpstream()
        try await fixture.git(["branch", "--no-track", "origin/main"], in: fixture.work)
        try await fixture.pushRemoteChange(line3: "REMOTE-line3")
        try await fixture.fullRefresh()
        try #require(fixture.service.selectedBranchNeedsUpstream)

        if stashChanges {
            try fixture.localEdit(line1: "LOCAL-line1")
            try await fixture.settle()
            await fixture.service.stashPullAndReapply()
        } else {
            await fixture.service.pull()
        }
        try await fixture.settle()

        try #require(fixture.service.lastError == nil)
        let upstream = try await fixture.git(["rev-parse", "--symbolic-full-name", "@{u}"], in: fixture.work)
        #expect(upstream == "refs/remotes/origin/main")
        let firstLine = stashChanges ? "LOCAL-line1" : "line1"
        #expect(try fixture.fileContents() == "\(firstLine)\nline2\nREMOTE-line3\n")
        #expect(try await fixture.stashCount() == 0)
    }

    @Test("pulling a branch with no upstream and no matching remote branch explains why")
    func pullWithNoMatchingRemoteBranch() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        // Rename the local branch to something the remote does not have, and drop tracking.
        _ = try await fixture.git(["branch", "--move", "orphan-branch"], in: fixture.work)
        try await fixture.unsetUpstream()
        try await fixture.fullRefresh()

        await fixture.service.pull()
        try await fixture.settle()

        // A clear, actionable message rather than Git's raw "no tracking information".
        #expect(fixture.service.lastError?.title == "Pull Failed")
        #expect(fixture.service.lastError?.detail?.contains("Push this branch first") == true)
    }

    // MARK: - Conflict resolution

    @Test("a conflicting pull surfaces the conflict and the in-progress merge")
    func conflictIsSurfaced() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.createMergeConflict()

        // The failed pull still refreshed, so the conflict is visible and known to be a merge.
        #expect(fixture.service.status.conflicts.map(\.path) == ["file.txt"])
        #expect(fixture.service.mergeOperation == .merge)
    }

    @Test("Use Mine keeps this branch's side and resolves the conflict")
    func useMineKeepsOurs() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try await fixture.createMergeConflict()
        let change = try #require(fixture.conflictChange)

        await fixture.service.resolveConflicts([change], keeping: .mine)
        try await fixture.waitUntil { fixture.service.status.conflicts.isEmpty }

        // The conflict is resolved to this branch's line. (Its content equals HEAD here,
        // so there is no staged diff to show — the merge is simply ready to commit.)
        #expect(fixture.service.status.conflicts.isEmpty)
        #expect(try fixture.fileContents() == "line1\nline2\nLOCAL-3\n")
    }

    @Test("Use Theirs takes the incoming side and resolves the conflict")
    func useTheirsTakesIncoming() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try await fixture.createMergeConflict()
        let change = try #require(fixture.conflictChange)

        await fixture.service.resolveConflicts([change], keeping: .theirs)
        try await fixture.waitUntil { fixture.service.status.conflicts.isEmpty }

        #expect(fixture.service.status.conflicts.isEmpty)
        #expect(try fixture.fileContents() == "line1\nline2\nREMOTE-3\n")
        // Taking the incoming line differs from HEAD, so it stages as a merge change.
        #expect(fixture.service.status.stagedChanges.map(\.path) == ["file.txt"])
    }

    @Test("Discard restores the file from the branch and resolves the conflict")
    func discardRestoresFromBranch() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try await fixture.createMergeConflict()
        let change = try #require(fixture.conflictChange)

        await fixture.service.discardConflicts([change])
        try await fixture.waitUntil { fixture.service.status.conflicts.isEmpty }

        #expect(fixture.service.status.conflicts.isEmpty)
        // HEAD is this branch's tip, which committed LOCAL-3.
        #expect(try fixture.fileContents() == "line1\nline2\nLOCAL-3\n")
    }

    @Test("Abort returns the worktree to the branch as it was before the merge")
    func abortReturnsToBranch() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try await fixture.createMergeConflict()
        #expect(fixture.service.mergeOperation == .merge)

        await fixture.service.abortMerge()
        try await fixture.waitUntil { fixture.service.mergeOperation == .none && fixture.service.status.isClean }

        // No merge in progress, no conflict, and the branch's committed content is intact.
        #expect(fixture.service.mergeOperation == .none)
        #expect(fixture.service.status.conflicts.isEmpty)
        #expect(fixture.service.status.isClean)
        #expect(try fixture.fileContents() == "line1\nline2\nLOCAL-3\n")
        // The merge was undone, so the branch is behind its upstream again.
        try await fixture.waitUntil { fixture.service.status.behind == 1 }
        #expect(fixture.service.status.behind == 1)
    }
}

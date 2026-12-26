import Foundation
import Testing
@testable import GitTreesCore

/// End-to-end tests against the real `git` binary.
///
/// The parser suites cover Git's output formats; these cover the other half — that the
/// argument vectors `GitClient` builds are the ones Git actually accepts, which no
/// amount of fixture parsing can prove.
@Suite(
    "GitClient integration",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct GitClientIntegrationTests {

    // MARK: - Fixture

    /// A throwaway repository with one commit, plus a runner for setup commands the
    /// client deliberately does not expose (`init`, `config`).
    struct Fixture {
        let root: URL
        let repository: URL
        let client = GitClient()
        private let runner = GitProcessRunner()

        init() async throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("gittrees-tests-\(UUID().uuidString)", isDirectory: true)
            // A space in the path proves nothing is being passed through a shell.
            repository = root.appendingPathComponent("summit repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)

            try await git(["init", "--quiet", "--initial-branch=main"])
            try await git(["config", "user.email", "tests@example.com"])
            try await git(["config", "user.name", "GitTrees Tests"])
            try await git(["config", "commit.gpgsign", "false"])
            // `GitClient` runs with the developer's real environment, so their global
            // excludes would otherwise decide which fixture paths count as untracked.
            // A repository-local override is the one setting that reaches every caller.
            let excludes = root.appendingPathComponent("empty-excludes", isDirectory: false)
            try "".write(to: excludes, atomically: true, encoding: .utf8)
            try await git(["config", "core.excludesFile", excludes.path])

            try write("hello\n", to: "README.md")
            try write("a\n", to: "src/a.txt")
            try write("b\n", to: "src/b.txt")
            try await git(["add", "-A"])
            try await git(["commit", "--quiet", "--message", "initial commit"])
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }

        @discardableResult
        func git(_ arguments: [String], in directory: URL? = nil) async throws -> GitResult {
            try await runner.run(
                GitCommand(
                    arguments,
                    workingDirectory: directory ?? repository,
                    // Keep the developer's own global config out of the test.
                    environmentOverrides: [
                        "GIT_CONFIG_GLOBAL": "/dev/null",
                        "GIT_CONFIG_SYSTEM": "/dev/null"
                    ]
                )
            )
        }

        func write(_ contents: String, to relativePath: String, in worktree: URL? = nil) throws {
            let url = (worktree ?? repository).appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }

        func worktreeRoot(_ name: String) -> URL {
            root.appendingPathComponent(name, isDirectory: true)
        }
    }

    // MARK: - Repository discovery

    @Test("a linked worktree resolves to the same repository as the main worktree")
    func discoveryFromLinkedWorktree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let linked = fixture.worktreeRoot("zpl engine")
        try await fixture.client.createWorktree(
            repository: fixture.repository,
            path: linked,
            newBranch: "feature/zpl-engine",
            startingAt: "main"
        )

        let fromMain = try await fixture.client.discoverRepository(at: fixture.repository)
        let fromLinked = try await fixture.client.discoverRepository(at: linked)

        // The whole worktree-first model depends on these being one repository.
        #expect(fromMain.id == fromLinked.id)
        #expect(fromMain.mainWorktreePath == fromLinked.mainWorktreePath)
        #expect(fromMain.name == "summit repo")
        #expect(!fromMain.isBare)
    }

    @Test("bare repositories whose names differ by a trailing space have distinct identities and remotes")
    func discoveryPreservesBareRepositoryPathWhitespace() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let plain = fixture.worktreeRoot("bare.git")
        let spaced = fixture.worktreeRoot("bare.git ")
        let plainRemote = "https://example.com/plain.git"
        let spacedRemote = "https://example.com/spaced.git"
        for (path, remote) in [(plain, plainRemote), (spaced, spacedRemote)] {
            try await fixture.git(["clone", "--quiet", "--bare", "--no-hardlinks", fixture.repository.path, path.path])
            try await fixture.git(["remote", "set-url", "origin", remote], in: path)
        }

        let plainRepository = try await fixture.client.discoverRepository(at: plain)
        let spacedRepository = try await fixture.client.discoverRepository(at: spaced)
        #expect(plainRepository.id != spacedRepository.id)

        let repositories = [(plainRepository, plain, plainRemote), (spacedRepository, spaced, spacedRemote)]
        for (repository, path, remote) in repositories {
            let expectedPath = path.resolvingSymlinksInPath().path
            #expect(repository.isBare)
            #expect(repository.id == expectedPath)
            #expect(repository.commandDirectory.path == expectedPath)
            let remotes = try await fixture.client.remotes(repository: repository.commandDirectory)
            #expect(remotes.map(\.fetchURL) == [remote])
        }

        let linked = fixture.worktreeRoot("linked checkout")
        try await fixture.git(["worktree", "add", "-qb", "topic", linked.path], in: spaced)
        let linkedRepository = try await fixture.client.discoverRepository(at: linked)
        #expect(linkedRepository == spacedRepository)
    }

    @Test("a directory outside any repository is rejected")
    func discoveryOutsideRepository() async throws {
        let empty = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }

        await #expect(throws: GitError.self) {
            try await GitClient().discoverRepository(at: empty)
        }
    }

    // MARK: - Initialising a repository

    @Test("an uninitialized folder can be turned into a repository and then opened")
    func initializeUninitializedFolder() async throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-init-\(UUID().uuidString)", isDirectory: true)
        // A space in the name, and existing content that must survive `git init`.
        let workspace = folder.appendingPathComponent("new workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let existing = workspace.appendingPathComponent("notes.txt")
        try "already here\n".write(to: existing, atomically: true, encoding: .utf8)

        let client = GitClient()

        // Precondition: this is the state the UI offers to fix.
        await #expect(throws: GitError.self) {
            try await client.discoverRepository(at: workspace)
        }

        try await client.initializeRepository(at: workspace)

        let repository = try await client.discoverRepository(at: workspace)
        #expect(repository.mainWorktreePath.standardizedFileURL == workspace.standardizedFileURL)
        #expect(repository.name == "new workspace")
        #expect(!repository.isBare)

        // Exactly one worktree, and it is the main one.
        let worktrees = try await client.worktrees(repository: workspace)
        #expect(worktrees.count == 1)
        #expect(worktrees[0].isMain)

        // Nothing on disk was disturbed; the existing file is simply untracked now.
        #expect(FileManager.default.fileExists(atPath: existing.path))
        let status = try await client.statusSummary(worktree: workspace)
        #expect(status.changes.contains { $0.kind == .untracked && $0.path == "notes.txt" })

        // A brand new repository has an unborn HEAD and no history.
        #expect(try await client.hasCommits(worktree: workspace) == false)
        #expect(try await client.log(worktree: workspace).isEmpty)
    }

    @Test("a working directory that does not exist is reported rather than crashing")
    func missingWorkingDirectoryIsReported() async throws {
        // Process.run() raises an uncatchable Objective-C exception for a missing
        // current directory, so the runner has to reject it first. This is the case a
        // worktree deleted from under the application hits.
        let missing = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-gone-\(UUID().uuidString)", isDirectory: true)

        do {
            try await GitClient().initializeRepository(at: missing)
            Issue.record("initializing a missing directory should have failed")
        } catch let error as GitError {
            guard case .launchFailed(_, let reason) = error else {
                Issue.record("expected launchFailed, got \(error)")
                return
            }
            #expect(reason.contains("no longer exists"))
        }
    }

    @Test("a working directory that is a file, not a directory, is also rejected")
    func fileAsWorkingDirectoryIsReported() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("notes.txt")
        try "x\n".write(to: file, atomically: true, encoding: .utf8)

        await #expect(throws: GitError.self) {
            try await GitClient().initializeRepository(at: file)
        }
    }

    @Test("a new workspace folder is created, initialised, and given a remote")
    func createWorkspaceFolderInitAndRemote() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-newws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // A space in the folder name proves the path is not passed through a shell.
        let workspace = root.appendingPathComponent("new workspace", isDirectory: true)
        let client = GitClient()

        try await client.createWorkspace(
            at: workspace,
            remoteName: "origin",
            remoteURL: "git@github.com:owner/summit.git"
        )

        #expect(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".git").path))

        let repository = try await client.discoverRepository(at: workspace)
        #expect(repository.mainWorktreePath.standardizedFileURL == workspace.standardizedFileURL)
        #expect(repository.name == "new workspace")

        let remotes = try await client.remotes(repository: workspace)
        #expect(remotes.map(\.name) == ["origin"])
        #expect(remotes.first?.fetchURL == "git@github.com:owner/summit.git")
    }

    @Test("creating a workspace where a folder already exists is refused")
    func createWorkspaceRefusesExistingDirectory() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-exists-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("taken", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            try await GitClient().createWorkspace(
                at: workspace,
                remoteName: "origin",
                remoteURL: "https://example.com/summit.git"
            )
            Issue.record("creating a workspace on an existing directory should have failed")
        } catch let error as GitError {
            guard case .couldNotCreateDirectory(_, let reason) = error else {
                Issue.record("expected couldNotCreateDirectory, got \(error)")
                return
            }
            #expect(reason.contains("already exists"))
        }
    }

    // MARK: - Worktrees

    @Test("worktree activity follows edits and still dates a clean worktree")
    func worktreeActivity() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let clean = try await fixture.client.worktreeActivity(worktree: fixture.repository)
        #expect(!clean.isDirty)
        #expect(clean.lastActivityAt != nil)

        try fixture.write("changed\n", to: "README.md")
        let editedAt = Date().addingTimeInterval(30)
        try FileManager.default.setAttributes(
            [.modificationDate: editedAt],
            ofItemAtPath: fixture.repository.appendingPathComponent("README.md").path
        )

        let dirty = try await fixture.client.worktreeActivity(worktree: fixture.repository)
        #expect(dirty.isDirty)
        let lastActivityAt = try #require(dirty.lastActivityAt)
        #expect(abs(lastActivityAt.timeIntervalSince(editedAt)) < 1)
    }

    @Test("creating, locking, unlocking and removing a worktree round-trips")
    func worktreeLifecycle() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client
        let path = fixture.worktreeRoot("scanner dir")

        try await client.createWorktree(
            repository: fixture.repository,
            path: path,
            newBranch: "bugfix/scanner",
            startingAt: "main"
        )

        var worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(worktrees.count == 2)
        let created = try #require(worktrees.first { $0.path.lastPathComponent == "scanner dir" })
        #expect(created.branchName == "bugfix/scanner")
        #expect(!created.isMain)
        #expect(!created.isLocked)

        try await client.lockWorktree(
            repository: fixture.repository,
            path: path,
            reason: "waiting on a build"
        )
        worktrees = try await client.worktrees(repository: fixture.repository)
        let locked = try #require(worktrees.first { $0.path.lastPathComponent == "scanner dir" })
        #expect(locked.isLocked)
        #expect(locked.lockReason == "waiting on a build")

        try await client.unlockWorktree(repository: fixture.repository, path: path)
        try await client.removeWorktree(repository: fixture.repository, path: path)

        worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(worktrees.count == 1)
        #expect(worktrees[0].isMain)
    }

    @Test("Git refuses a second worktree for a branch that is already checked out")
    func branchAlreadyCheckedOut() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let path = fixture.worktreeRoot("second-main")

        // `main` is checked out in the main worktree, so this must fail rather than
        // being worked around.
        await #expect(throws: GitError.self) {
            try await fixture.client.createWorktree(
                repository: fixture.repository,
                path: path,
                checkingOut: "main"
            )
        }
        #expect(!FileManager.default.fileExists(atPath: path.path))
        #expect(try await fixture.client.worktrees(repository: fixture.repository).count == 1)
    }

    @Test("a failed checkout hook preserves the attached worktree and its files")
    func failedWorktreeCheckoutHook() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        try await fixture.git(["branch", "topic"])
        let hook = fixture.repository.appendingPathComponent(".git/hooks/post-checkout")
        try await fixture.git(["config", "core.hooksPath", hook.deletingLastPathComponent().path])
        try "#!/bin/sh\nprintf 'hook output\\n' > hook-output.txt\nexit 1\n".write(
            to: hook, atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let path = fixture.worktreeRoot("hook checkout")

        await #expect(throws: GitError.self) {
            try await fixture.client.createWorktree(repository: fixture.repository, path: path, checkingOut: "topic")
        }

        #expect(try await fixture.git(["symbolic-ref", "HEAD"], in: path).trimmedStdout == "refs/heads/topic")
        #expect(try String(contentsOf: path.appendingPathComponent("hook-output.txt"), encoding: .utf8) == "hook output\n")
    }

    @Test("a worktree whose directory is deleted is reported as prunable, then pruned")
    func prunableWorktree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client
        let path = fixture.worktreeRoot("gone")

        try await client.createWorktree(
            repository: fixture.repository,
            path: path,
            newBranch: "chore/gone",
            startingAt: "main"
        )
        try FileManager.default.removeItem(at: path)

        var worktrees = try await client.worktrees(repository: fixture.repository)
        let stale = try #require(worktrees.first { $0.path.lastPathComponent == "gone" })
        #expect(stale.isPrunable)
        #expect(stale.isMissingOnDisk)

        _ = try await client.pruneWorktrees(repository: fixture.repository)
        worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(!worktrees.contains { $0.path.lastPathComponent == "gone" })
    }

    @Test("Git refuses to remove a worktree with local changes unless forced")
    func removalOfDirtyWorktreeRequiresForce() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client
        let path = fixture.worktreeRoot("dirty")

        try await client.createWorktree(
            repository: fixture.repository,
            path: path,
            newBranch: "feature/dirty",
            startingAt: "main"
        )
        try fixture.write("local edit\n", to: "README.md", in: path)
        try fixture.write("untracked\n", to: "scratch.txt", in: path)

        // What the removal sheet shows the user before offering to force.
        let status = try await client.statusSummary(worktree: path)
        #expect(!status.isClean)
        #expect(status.dirtySummary.contains("1 modified file"))
        #expect(status.dirtySummary.contains("1 untracked file"))

        // The default removal must fail rather than silently discarding the work.
        await #expect(throws: GitError.self) {
            try await client.removeWorktree(repository: fixture.repository, path: path)
        }
        #expect(FileManager.default.fileExists(atPath: path.path))

        // Forcing is a separate, explicit action.
        try await client.removeWorktree(repository: fixture.repository, path: path, force: true)
        let worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(!worktrees.contains { $0.path.lastPathComponent == "dirty" })
    }

    // MARK: - Branches

    @Test("branches report the worktree holding them")
    func branchWorktreeAssociation() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try await fixture.git(["branch", "develop"])
        let path = fixture.worktreeRoot("zpl")
        try await client.createWorktree(
            repository: fixture.repository,
            path: path,
            newBranch: "feature/zpl",
            startingAt: "main"
        )

        let branches = try await client.branches(repository: fixture.repository)
        let names = Set(branches.map(\.name))
        #expect(names == ["main", "develop", "feature/zpl"])

        let zpl = try #require(branches.first { $0.name == "feature/zpl" })
        #expect(zpl.worktreePath?.standardizedFileURL == path.standardizedFileURL)

        let develop = try #require(branches.first { $0.name == "develop" })
        #expect(develop.worktreePath == nil)
        #expect(!develop.hasUpstream)
    }

    @Test("checking out a free branch switches the main worktree")
    func checkoutSwitchesMainWorktree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try await fixture.git(["branch", "develop"])
        try await client.checkout(worktree: fixture.repository, branch: "develop")

        var worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(worktrees.first { $0.isMain }?.branchName == "develop")

        try await client.checkout(worktree: fixture.repository, branch: "main")
        worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(worktrees.first { $0.isMain }?.branchName == "main")
    }

    @Test("checkout of a branch already live in another worktree is refused")
    func checkoutRefusedWhenCheckedOutElsewhere() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client
        let linked = fixture.worktreeRoot("linked")

        try await client.createWorktree(
            repository: fixture.repository,
            path: linked,
            newBranch: "feature/linked",
            startingAt: "main"
        )

        await #expect(throws: GitError.self) {
            try await client.checkout(worktree: fixture.repository, branch: "feature/linked")
        }

        let worktrees = try await client.worktrees(repository: fixture.repository)
        #expect(worktrees.first { $0.isMain }?.branchName == "main")
        #expect(worktrees.first { $0.path == linked.standardizedFileURL }?.branchName == "feature/linked")
    }

    // MARK: - Identity

    @Test("the local commit identity can be read, changed and cleared")
    func localIdentityRoundTrip() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        // The fixture sets both with `git config`, i.e. --local.
        var identity = try await client.identity(directory: fixture.repository)
        #expect(identity.name == "GitTrees Tests")
        #expect(identity.email == "tests@example.com")
        #expect(identity.localName == "GitTrees Tests")
        #expect(identity.scope == .repository)
        #expect(identity.displayName == "GitTrees Tests <tests@example.com>")

        try await client.setLocalIdentity(
            repository: fixture.repository,
            name: "Other Dev",
            email: "other@example.com"
        )
        identity = try await client.identity(directory: fixture.repository)
        #expect(identity.name == "Other Dev")
        #expect(identity.email == "other@example.com")

        // Clearing must succeed even though `git config --unset` exits 5 for a key that
        // is already absent.
        try await client.setLocalIdentity(repository: fixture.repository, name: nil, email: nil)
        identity = try await client.identity(directory: fixture.repository)
        #expect(identity.localName == nil)
        #expect(identity.localEmail == nil)
        try await client.setLocalIdentity(repository: fixture.repository, name: nil, email: nil)
    }

    @Test("a local identity set on the repository is visible from a linked worktree")
    func identityIsSharedAcrossWorktrees() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client
        let linked = fixture.worktreeRoot("linked")

        try await client.createWorktree(
            repository: fixture.repository,
            path: linked,
            newBranch: "feature/linked",
            startingAt: "main"
        )
        try await client.setLocalIdentity(
            repository: fixture.repository,
            name: "Shared Dev",
            email: "shared@example.com"
        )

        // --local config lives in the common git dir, which is what makes this a
        // repository-wide setting rather than a per-worktree one.
        let identity = try await client.identity(directory: linked)
        #expect(identity.name == "Shared Dev")
        #expect(identity.localEmail == "shared@example.com")
        #expect(identity.scope == .repository)
    }

    // MARK: - Remotes

    @Test("remotes are listed with their fetch URLs, in Git's order")
    func remoteListing() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        #expect(try await fixture.client.remotes(repository: fixture.repository).isEmpty)

        try await fixture.git(["remote", "add", "origin", "https://example.com/summit.git"])
        try await fixture.git(["remote", "add", "gitea", "https://git.internal/summit.git"])

        let remotes = try await fixture.client.remotes(repository: fixture.repository)
        #expect(remotes.map(\.name) == ["gitea", "origin"])
        #expect(remotes.first { $0.name == "origin" }?.fetchURL == "https://example.com/summit.git")
        #expect(remotes.first { $0.name == "gitea" }?.fetchURL == "https://git.internal/summit.git")
    }

    @Test("a remote can be added, and is then listed with its URL")
    func addRemote() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        #expect(try await client.remotes(repository: fixture.repository).isEmpty)

        try await client.addRemote(
            repository: fixture.repository,
            name: "origin",
            url: "git@github.com:owner/summit.git"
        )

        let remotes = try await client.remotes(repository: fixture.repository)
        #expect(remotes.count == 1)
        #expect(remotes[0].name == "origin")
        #expect(remotes[0].fetchURL == "git@github.com:owner/summit.git")
    }

    @Test("set-url repoints an existing remote, e.g. to an SSH config alias")
    func setRemoteURLRepointsExisting() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try await client.addRemote(
            repository: fixture.repository,
            name: "origin",
            url: "git@github.com:Nalcus/homepage.git"
        )

        try await client.setRemoteURL(
            repository: fixture.repository,
            name: "origin",
            url: "git@github-ctx:Nalcus/homepage.git"
        )

        let remotes = try await client.remotes(repository: fixture.repository)
        #expect(remotes.map(\.fetchURL) == ["git@github-ctx:Nalcus/homepage.git"])
    }

    @Test("set-url on a remote that does not exist is surfaced as an error")
    func setRemoteURLUnknownRemote() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        await #expect(throws: GitError.self) {
            try await fixture.client.setRemoteURL(
                repository: fixture.repository,
                name: "origin",
                url: "git@github-ctx:Nalcus/homepage.git"
            )
        }
    }

    @Test("adding a remote whose name is taken is refused by Git")
    func addDuplicateRemote() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try await client.addRemote(
            repository: fixture.repository,
            name: "origin",
            url: "https://example.com/a.git"
        )
        await #expect(throws: GitError.self) {
            try await client.addRemote(
                repository: fixture.repository,
                name: "origin",
                url: "https://example.com/b.git"
            )
        }

        // The original must be untouched by the failed attempt.
        let remotes = try await client.remotes(repository: fixture.repository)
        #expect(remotes.map(\.fetchURL) == ["https://example.com/a.git"])
    }

    @Test("a remote name Git rejects is surfaced as an error, not silently accepted")
    func addRemoteWithInvalidName() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        await #expect(throws: GitError.self) {
            try await fixture.client.addRemote(
                repository: fixture.repository,
                name: "bad name/../..",
                url: "https://example.com/a.git"
            )
        }
        #expect(try await fixture.client.remotes(repository: fixture.repository).isEmpty)
    }

    @Test("a repository created here can be given a remote and then publish to it")
    func initThenAddRemoteThenPublish() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-e2e-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let client = GitClient()
        let runner = GitProcessRunner()
        func git(_ arguments: [String], in directory: URL) async throws {
            _ = try await runner.run(GitCommand(arguments, workingDirectory: directory))
        }

        // The whole flow the Add Remote feature exists to unblock: init, commit,
        // add a remote, publish.
        try await client.initializeRepository(at: workspace)
        try await git(["config", "user.email", "tests@example.com"], in: workspace)
        try await git(["config", "user.name", "GitTrees Tests"], in: workspace)
        try "hello\n".write(
            to: workspace.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try await client.stage(worktree: workspace, paths: ["README.md"])
        _ = try await client.commit(worktree: workspace, message: "initial commit")

        let server = root.appendingPathComponent("server.git", isDirectory: true)
        try await git(["init", "--quiet", "--bare", server.path], in: root)
        try await client.addRemote(repository: workspace, name: "origin", url: server.path)

        _ = try await client.push(worktree: workspace, remote: "origin", setUpstream: true)

        let branches = try await client.branches(repository: workspace)
        let current = try #require(branches.first { $0.worktreePath != nil })
        #expect(current.upstreamName == "origin/\(current.name)")
    }

    @Test("publishing a branch uses the named remote rather than assuming origin")
    func pushSetsUpstreamOnNamedRemote() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        // A bare repository standing in for a server, deliberately not called "origin".
        let server = fixture.worktreeRoot("server.git")
        try await fixture.git(["init", "--quiet", "--bare", server.path], in: fixture.root)
        try await fixture.git(["remote", "add", "gitea", server.path])

        try await client.push(worktree: fixture.repository, remote: "gitea", setUpstream: true)

        let branches = try await client.branches(repository: fixture.repository)
        let main = try #require(branches.first { $0.name == "main" })
        #expect(main.upstreamName == "gitea/main")
        #expect(main.ahead == 0)
        #expect(main.behind == 0)
    }

    @Test("publishing without a remote is refused rather than defaulting to origin")
    func pushWithoutRemoteIsRefused() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        await #expect(throws: GitError.self) {
            _ = try await fixture.client.push(worktree: fixture.repository, remote: nil, setUpstream: true)
        }
    }

    @Test("fetching a named remote addresses only that remote")
    func fetchNamedRemote() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        let server = fixture.worktreeRoot("server.git")
        try await fixture.git(["init", "--quiet", "--bare", server.path], in: fixture.root)
        try await fixture.git(["remote", "add", "gitea", server.path])
        try await client.push(worktree: fixture.repository, remote: "gitea", setUpstream: true)

        // Naming a remote that does not exist must fail, proving the name is really used.
        await #expect(throws: GitError.self) {
            _ = try await client.fetch(worktree: fixture.repository, remote: "origin")
        }
        _ = try await client.fetch(worktree: fixture.repository, remote: "gitea")
    }

    // MARK: - Status, staging, diff, commit

    @Test("status reflects modified, staged, untracked, renamed and deleted paths")
    func statusAcrossChangeKinds() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nchanged\n", to: "README.md")
        try fixture.write("new\n", to: "docs/new note.md")
        try fixture.write("staged\n", to: "staged.txt")
        try await fixture.git(["add", "staged.txt"])
        try await fixture.git(["mv", "src/a.txt", "src/renamed a.txt"])
        try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("src/b.txt"))

        let status = try await client.statusSummary(worktree: fixture.repository)
        #expect(status.branch == "main")

        let readme = try #require(status.changes.first { $0.path == "README.md" })
        #expect(readme.worktreeStatus == .modified)

        let staged = try #require(status.changes.first { $0.path == "staged.txt" })
        #expect(staged.hasStagedChanges)

        let renamed = try #require(status.changes.first { $0.path == "src/renamed a.txt" })
        #expect(renamed.indexStatus == .renamed)
        #expect(renamed.originalPath == "src/a.txt")

        // --untracked-files=all lists the file itself, not just its directory, which is
        // what makes per-file staging possible.
        #expect(status.changes.contains { $0.kind == .untracked && $0.path == "docs/new note.md" })
    }

    @Test("ignoring an untracked path drops it from status")
    func ignoreUntrackedPath() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("scratch\n", to: "docs/new note.md")
        var status = try await fixture.client.statusSummary(worktree: fixture.repository)
        #expect(status.changes.contains { $0.kind == .untracked && $0.path == "docs/new note.md" })

        try Gitignore.append(
            pattern: Gitignore.pattern(forPath: "docs/new note.md"),
            inWorktree: fixture.repository
        )

        status = try await fixture.client.statusSummary(worktree: fixture.repository)
        #expect(!status.changes.contains { $0.path == "docs/new note.md" })
        let gitignore = try String(
            contentsOf: fixture.repository.appendingPathComponent(".gitignore"),
            encoding: .utf8
        )
        #expect(gitignore.contains("/docs/new note.md"))
    }

    @Test("a local exclude written to the common git dir hides a path in every worktree")
    func localExcludeAppliesToLinkedWorktrees() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let linked = fixture.worktreeRoot("side work")
        try await fixture.client.createWorktree(
            repository: fixture.repository,
            path: linked,
            newBranch: "feature/side",
            startingAt: "main"
        )
        try fixture.write("noise\n", to: "build/out.o", in: linked)

        let repository = try await fixture.client.discoverRepository(at: linked)
        let exclude = Gitignore.fileURL(
            for: .local,
            worktree: linked,
            commonGitDir: repository.commonGitDir
        )
        // The rule goes in the shared git directory, not the linked worktree's own one:
        // Git never reads `.git/worktrees/<name>/info/exclude`.
        #expect(exclude.path.hasSuffix(".git/info/exclude"))
        #expect(try Gitignore.append(pattern: Gitignore.pattern(forDirectory: "build"), to: exclude))

        let status = try await fixture.client.statusSummary(worktree: linked)
        #expect(!status.changes.contains { $0.path.hasPrefix("build/") })
        // Nothing was added to the worktree itself, so there is no .gitignore to commit.
        #expect(!FileManager.default.fileExists(atPath: linked.appendingPathComponent(".gitignore").path))
    }

    @Test("an ignore rule can be previewed against the untracked paths it would hide")
    func previewIgnorePattern() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("x\n", to: "build/out.o")
        try fixture.write("y\n", to: "build/nested/deep.o")
        try fixture.write("log\n", to: "run.log")
        try fixture.write("keep\n", to: "docs/note.md")

        let folder = try await client.pathsHidden(
            byIgnorePattern: Gitignore.pattern(forDirectory: "build"),
            worktree: fixture.repository
        )
        #expect(folder.sorted() == ["build/nested/deep.o", "build/out.o"])

        let extensions = try await client.pathsHidden(
            byIgnorePattern: "*.log",
            worktree: fixture.repository
        )
        #expect(extensions == ["run.log"])

        // A rule that catches nothing says so, rather than reporting the whole list.
        let nothing = try await client.pathsHidden(
            byIgnorePattern: "/no-such-thing/",
            worktree: fixture.repository
        )
        #expect(nothing.isEmpty)
    }

    @Test("a captured baseline previews the same paths as the one-shot walk")
    func previewIgnoreReusesBaseline() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("x\n", to: "build/out.o")
        try fixture.write("y\n", to: "build/nested/deep.o")
        try fixture.write("log\n", to: "run.log")

        // The baseline is captured once and reused for several patterns; each must match
        // what the self-contained call computes, so the optimisation is invisible.
        let baseline = try await client.ignorePreviewBaseline(worktree: fixture.repository)
        for pattern in [Gitignore.pattern(forDirectory: "build"), "*.log", "/no-such-thing/"] {
            let viaBaseline = try await client.pathsHidden(byIgnorePattern: pattern, baseline: baseline)
            let oneShot = try await client.pathsHidden(byIgnorePattern: pattern, worktree: fixture.repository)
            #expect(viaBaseline == oneShot)
        }
    }

    @Test("a baseline with no untracked files hides nothing")
    func previewIgnoreBaselineWithCleanTree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        // The fixture's tree is committed and clean, so there is nothing a rule could hide.
        let baseline = try await fixture.client.ignorePreviewBaseline(worktree: fixture.repository)
        #expect(baseline.untracked.isEmpty)
        let hidden = try await fixture.client.pathsHidden(byIgnorePattern: "*", baseline: baseline)
        #expect(hidden.isEmpty)
    }

    @Test("the preview does not write anything to the worktree")
    func previewIgnoreLeavesNoTrace() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try fixture.write("x\n", to: "build/out.o")
        _ = try await fixture.client.pathsHidden(
            byIgnorePattern: "/build/",
            worktree: fixture.repository
        )

        #expect(!FileManager.default.fileExists(atPath: fixture.repository.appendingPathComponent(".gitignore").path))
        let status = try await fixture.client.statusSummary(worktree: fixture.repository)
        #expect(status.changes.map(\.path) == ["build/out.o"])
    }

    // MARK: - History filtering

    @Test("a revision range limits the log to the current branch's own commits")
    func logLimitedToCurrentBranch() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        // A feature branch off main with two commits of its own.
        try await fixture.git(["checkout", "--quiet", "-b", "feature/x"])
        try fixture.write("one\n", to: "feature-a.txt")
        try await fixture.git(["add", "-A"])
        try await fixture.git(["commit", "--quiet", "--message", "feature commit 1"])
        try fixture.write("two\n", to: "feature-b.txt")
        try await fixture.git(["add", "-A"])
        try await fixture.git(["commit", "--quiet", "--message", "feature commit 2"])

        // Full history includes main's "initial commit" behind the two feature commits.
        let full = try await client.log(worktree: fixture.repository)
        #expect(full.count == 3)

        // Limited to main..HEAD, only the branch's own commits remain, newest first.
        let branchOnly = try await client.log(worktree: fixture.repository, revisions: ["main..HEAD"])
        #expect(branchOnly.map(\.subject) == ["feature commit 2", "feature commit 1"])

        // On the base branch itself, main..HEAD is empty rather than an error.
        try await fixture.git(["checkout", "--quiet", "main"])
        let onMain = try await client.log(worktree: fixture.repository, revisions: ["main..HEAD"])
        #expect(onMain.isEmpty)
    }

    // MARK: - Stash list and diff

    private struct InterveningStashRunner: GitRunning {
        let otherWorktree: URL
        let message: String
        private let git = GitProcessRunner()

        func run(_ command: GitCommand) async throws -> GitResult {
            let result = try await git.run(command)
            if command.arguments.starts(with: ["stash", "push"]) {
                // Stash in the sibling after the real push exits and before the client sees its result.
                _ = try await git.run(GitCommand(
                    ["stash", "push", "--message", message], workingDirectory: otherWorktree
                ))
            }
            return result
        }
    }

    @Test("manual stash push returns its own commit when a sibling pushes the same message")
    func stashPushIdentifiesItsOwnCommit() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        // Both stashes have the same base and reflog subject, even including Git's branch label.
        try await fixture.git(["switch", "--quiet", "--detach"])
        let sibling = fixture.worktreeRoot("sibling")
        try await fixture.git(["worktree", "add", "--quiet", "--detach", sibling.path])
        try fixture.write("hello\nmanual edit\n", to: "README.md")
        try "hello\nsibling edit\n".write(
            to: sibling.appendingPathComponent("README.md"), atomically: true, encoding: .utf8
        )

        let message = "same stash message"
        let client = GitClient(runner: InterveningStashRunner(otherWorktree: sibling, message: message))
        let commit = try #require(try await client.stashPush(worktree: fixture.repository, message: message))
        let stashes = try await client.stashes(repository: fixture.repository)
        try #require(stashes.count == 2)
        #expect(stashes.map(\.message) == [message, message])
        #expect(commit == stashes[1].commit)
        #expect(commit != stashes[0].commit)
        let diff = try await client.stashDiff(repository: fixture.repository, commit: commit)
        #expect(diff.contains("+manual edit"))
        #expect(!diff.contains("+sibling edit"))
        let subjects = try await fixture.git(["stash", "list", "--format=%gs"]).stdoutText.split(separator: "\n")
        #expect(subjects == ["On (no branch): \(message)", "On (no branch): \(message)"])
        #expect(try await fixture.git(["show", "-s", "--format=%B", commit]).trimmedStdout == subjects[1])
    }

    @Test("the stash list reports each entry's message, branch and commit, newest first")
    func listsStashes() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nfirst\n", to: "README.md")
        let first = try #require(try await client.stashPush(worktree: fixture.repository, message: "first work"))
        try fixture.write("hello\nsecond\n", to: "README.md")
        let second = try #require(try await client.stashPush(worktree: fixture.repository, message: "second work"))

        let stashes = try await client.stashes(repository: fixture.repository)
        #expect(stashes.count == 2)
        // Newest first, matching the stack order.
        #expect(stashes.map(\.commit) == [second, first])
        #expect(stashes.map(\.message) == ["second work", "first work"])
        #expect(stashes.allSatisfy { $0.branch == "main" })
        #expect(stashes[0].selector == "stash@{0}")
    }

    @Test("a stash diff shows tracked edits and the untracked files it captured")
    func showsStashDiff() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nedited\n", to: "README.md")
        try fixture.write("scratch\n", to: "notes/new.txt")
        let commit = try #require(
            try await client.stashPush(worktree: fixture.repository, message: "with untracked")
        )

        let diff = try await client.stashDiff(repository: fixture.repository, commit: commit)
        #expect(diff.contains("README.md"))
        #expect(diff.contains("+edited"))
        // `--include-untracked` means the new file is part of the patch.
        #expect(diff.contains("notes/new.txt"))
    }

    @Test("a large stash preview pages through the complete patch, including long UTF-8 lines")
    func pagesLargeStashDiff() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\n" + String(repeating: "edited\n", count: 4_000), to: "README.md")
        try fixture.write(String(repeating: "é🙂", count: 25_000) + "\n", to: "notes/new.txt")
        let commit = try #require(
            try await client.stashPush(worktree: fixture.repository, message: "large patch")
        )

        let original = try await client.stashDiff(repository: fixture.repository, commit: commit)
        let preview = try await client.stashDiffPreview(repository: fixture.repository, commit: commit)
        var cursor: StashDiffPreview.Cursor? = .start
        var pages: [String] = []
        while let start = cursor {
            let page = try await preview.page(startingAt: start)
            #expect(!page.text.isEmpty)
            #expect(page.text.utf8.count <= 64 * 1_024)
            #expect(page.text.utf8.filter { $0 == 0x0A }.count <= 1_500)
            if let next = page.nextCursor { try #require(next.offset > start.offset) }
            pages.append(page.text)
            cursor = page.nextCursor
        }
        #expect(pages.count > 3)
        #expect(pages.joined() == original)
    }

    @Test("stash push can leave untracked files in place")
    func stashWithoutUntracked() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nedited\n", to: "README.md")
        try fixture.write("scratch\n", to: "leftover.txt")
        let created = try await client.stashPush(
            worktree: fixture.repository,
            message: "tracked only",
            includeUntracked: false
        )
        let commit = try #require(created)
        #expect(try await client.stashes(repository: fixture.repository).map(\.commit) == [commit])
        let diff = try await client.stashDiff(repository: fixture.repository, commit: commit)
        #expect(diff.contains("+edited"))
        #expect(!diff.contains("leftover.txt"))

        // The tracked edit is stashed; the untracked file is still on disk and reported.
        let status = try await client.statusSummary(worktree: fixture.repository)
        #expect(status.changes.map(\.path) == ["leftover.txt"])
        #expect(status.changes.first?.kind == .untracked)
    }

    // MARK: - Moving changes into a worktree

    @Test("a stash round trip carries staged, unstaged and untracked work into a new worktree")
    func stashMovesChangesToNewWorktree() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nunstaged\n", to: "README.md")
        try fixture.write("a\nstaged\n", to: "src/a.txt")
        try await client.stage(worktree: fixture.repository, paths: ["src/a.txt"])
        try fixture.write("new\n", to: "notes/todo.md")

        let head = try await client.headCommit(worktree: fixture.repository)
        let stash = try await client.stashPush(worktree: fixture.repository, message: "GitTrees: feature/moved")
        let commit = try #require(stash)

        // The source worktree is left clean — this is a move, not a copy.
        #expect(try await client.statusSummary(worktree: fixture.repository).isClean)

        let destination = fixture.worktreeRoot("moved work")
        try await client.createWorktree(
            repository: fixture.repository,
            path: destination,
            newBranch: "feature/moved",
            startingAt: try #require(head)
        )
        try await client.stashApply(worktree: destination, stash: commit, restoringIndex: true)

        let status = try await client.statusSummary(worktree: destination)
        // The staged/unstaged split survives the transfer, which a patch file would lose.
        #expect(status.stagedChanges.map(\.path) == ["src/a.txt"])
        #expect(status.unstagedChanges.map(\.path).sorted() == ["README.md", "notes/todo.md"])
        #expect(status.changes.contains { $0.path == "notes/todo.md" && $0.kind == .untracked })

        let selector = try await client.stashSelector(repository: fixture.repository, forCommit: commit)
        #expect(selector == "stash@{0}")
        try await client.stashDrop(repository: fixture.repository, commit: commit)
        #expect(try await client.stashSelector(repository: fixture.repository, forCommit: commit) == nil)
    }

    @Test("stashing a clean worktree reports that there was nothing to move")
    func stashPushWithNothingToStash() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let stash = try await fixture.client.stashPush(worktree: fixture.repository, message: "nothing")
        #expect(stash == nil)
        #expect(try await fixture.client.stashes(repository: fixture.repository).isEmpty)
    }

    @Test("a sibling's stash does not turn a no-op into a successful stash", arguments: [true, false])
    func stashPushIgnoresSiblingStashAfterNoOp(includeUntracked: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let sibling = fixture.worktreeRoot("sibling")
        try await fixture.git(["worktree", "add", "--quiet", "--detach", sibling.path])
        try "hello\nsibling edit\n".write(
            to: sibling.appendingPathComponent("README.md"), atomically: true, encoding: .utf8
        )
        if !includeUntracked { try fixture.write("scratch\n", to: "leftover.txt") }

        let message = "same stash message"
        let client = GitClient(runner: InterveningStashRunner(otherWorktree: sibling, message: message))
        let stash = try await client.stashPush(
            worktree: fixture.repository, message: message, includeUntracked: includeUntracked
        )
        #expect(stash == nil)
        #expect(try await client.stashes(repository: fixture.repository).map(\.message) == [message])
        let status = try await client.statusSummary(worktree: fixture.repository)
        #expect(status.changes.map(\.path) == (includeUntracked ? [] : ["leftover.txt"]))
    }

    @Test("a stash selector is resolved by commit, not by position in the stack")
    func stashSelectorFollowsTheCommit() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nfirst\n", to: "README.md")
        let first = try #require(try await client.stashPush(worktree: fixture.repository, message: "first"))
        try fixture.write("hello\nsecond\n", to: "README.md")
        let second = try #require(try await client.stashPush(worktree: fixture.repository, message: "second"))

        // The newer entry pushed the older one down the stack; addressing by commit is
        // what keeps a drop from taking the wrong one.
        #expect(try await client.stashSelector(repository: fixture.repository, forCommit: second) == "stash@{0}")
        #expect(try await client.stashSelector(repository: fixture.repository, forCommit: first) == "stash@{1}")

        // Simulate an external Git process holding the shared ref lock.
        let lock = fixture.repository.appendingPathComponent(".git/refs/stash.lock")
        try Data().write(to: lock)
        await #expect(throws: GitError.self) {
            try await client.stashDrop(repository: fixture.repository, commit: first)
        }
        #expect(try await client.stashes(repository: fixture.repository).map(\.commit) == [second, first])
        try FileManager.default.removeItem(at: lock)

        try await client.stashDrop(repository: fixture.repository, commit: first)
        let remaining = try await client.stashes(repository: fixture.repository)
        #expect(remaining.map(\.commit) == [second])
        #expect(remaining.first?.message == "second")
        try await client.stashDrop(repository: fixture.repository, commit: first)
        #expect(try await client.stashes(repository: fixture.repository).map(\.commit) == [second])

        try fixture.write("hello\nthird\n", to: "README.md")
        let third = try #require(try await client.stashPush(worktree: fixture.repository, message: "third"))
        try await client.stashDrop(repository: fixture.repository, commit: third)
        #expect(try await fixture.git(["rev-parse", "refs/stash"]).trimmedStdout == second)
        #expect(try await client.stashes(repository: fixture.repository).map(\.commit) == [second])
    }

    @Test("staging and unstaging a file moves it between the two lists")
    func stageAndUnstage() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nchanged\n", to: "README.md")

        try await client.stage(worktree: fixture.repository, paths: ["README.md"])
        var status = try await client.statusSummary(worktree: fixture.repository)
        #expect(status.stagedChanges.map(\.path) == ["README.md"])
        #expect(status.unstagedChanges.isEmpty)

        try await client.unstage(worktree: fixture.repository, paths: ["README.md"])
        status = try await client.statusSummary(worktree: fixture.repository)
        #expect(status.stagedChanges.isEmpty)
        #expect(status.unstagedChanges.map(\.path) == ["README.md"])
    }

    @Test("unstaging works before the first commit, where there is no HEAD to restore from")
    func unstageOnUnbornHead() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-unborn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let runner = GitProcessRunner()
        try await runner.run(GitCommand(["init", "--quiet", "--initial-branch=main"], workingDirectory: root))
        try "x\n".write(to: root.appendingPathComponent("first.txt"), atomically: true, encoding: .utf8)

        let client = GitClient()
        #expect(try await client.hasCommits(worktree: root) == false)

        try await client.stage(worktree: root, paths: ["first.txt"])
        #expect(try await client.statusSummary(worktree: root).stagedChanges.count == 1)

        try await client.unstage(worktree: root, paths: ["first.txt"])
        let status = try await client.statusSummary(worktree: root)
        #expect(status.stagedChanges.isEmpty)
        #expect(status.changes.contains { $0.kind == .untracked })
    }

    @Test("diffs are produced for tracked and untracked files, on both sides of the index")
    func diffs() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nchanged\n", to: "README.md")
        try fixture.write("brand new\n", to: "notes.txt")

        let unstaged = try await client.diff(worktree: fixture.repository, path: "README.md", staged: false)
        #expect(unstaged.contains("+changed"))

        try await client.stage(worktree: fixture.repository, paths: ["README.md"])
        let stagedDiff = try await client.diff(worktree: fixture.repository, path: "README.md", staged: true)
        #expect(stagedDiff.contains("+changed"))
        // Once staged there is nothing left between the index and the working tree.
        #expect(try await client.diff(worktree: fixture.repository, path: "README.md", staged: false).isEmpty)

        // `git diff` ignores untracked paths, so these go through --no-index, which
        // exits 1 on difference and must not be treated as a failure.
        let untracked = try await client.diffUntracked(worktree: fixture.repository, path: "notes.txt")
        #expect(untracked.contains("+brand new"))
    }

    @Test("committing advances HEAD and clears the staged list")
    func commitStagedChanges() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nchanged\n", to: "README.md")
        try await client.stage(worktree: fixture.repository, paths: ["README.md"])
        _ = try await client.commit(worktree: fixture.repository, message: "update readme")

        let status = try await client.statusSummary(worktree: fixture.repository)
        #expect(status.isClean)

        let history = try await client.log(worktree: fixture.repository, limit: 10)
        #expect(history.count == 2)
        #expect(history.first?.subject == "update readme")
        #expect(history.first?.authorName == "GitTrees Tests")
        #expect(history.last?.subject == "initial commit")
    }

    @Test("inspecting a commit returns its message, files and the patch it introduced")
    func commitInspection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client

        try fixture.write("hello\nchanged\n", to: "README.md")
        try fixture.write("brand new\n", to: "notes.txt")
        try await client.stage(worktree: fixture.repository, paths: ["README.md", "notes.txt"])
        _ = try await client.commit(
            worktree: fixture.repository,
            message: "update readme\n\nAdds notes and edits the greeting."
        )

        let history = try await client.log(worktree: fixture.repository, limit: 5)
        let head = try #require(history.first)
        let detail = try await client.commitDetail(worktree: fixture.repository, hash: head.hash)

        #expect(detail.hash == head.hash)
        #expect(detail.subject == "update readme")
        #expect(detail.body.contains("Adds notes and edits the greeting."))
        #expect(detail.authorName == "GitTrees Tests")
        #expect(detail.authorEmail == "tests@example.com")
        #expect(!detail.isRoot)
        #expect(detail.files.contains { $0.path == "README.md" && $0.status == .modified })
        #expect(detail.files.contains { $0.path == "notes.txt" && $0.status == .added })

        let readme = try await client.commitDiff(
            worktree: fixture.repository,
            hash: detail.hash,
            path: "README.md"
        )
        #expect(readme.contains("+changed"))

        let notes = try await client.commitDiff(
            worktree: fixture.repository,
            hash: detail.hash,
            path: "notes.txt"
        )
        #expect(notes.contains("+brand new"))
        #expect(notes.contains("new file"))
    }

    @Test("the initial commit is inspectable against the empty tree")
    func rootCommitInspection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let history = try await fixture.client.log(worktree: fixture.repository, limit: 5)
        let root = try #require(history.last)
        let detail = try await fixture.client.commitDetail(worktree: fixture.repository, hash: root.hash)

        #expect(detail.isRoot)
        #expect(detail.subject == "initial commit")
        #expect(detail.files.contains { $0.path == "README.md" && $0.status == .added })
        #expect(detail.files.contains { $0.path == "src/a.txt" && $0.status == .added })

        let diff = try await fixture.client.commitDiff(
            worktree: fixture.repository,
            hash: root.hash,
            path: "README.md"
        )
        #expect(diff.contains("+hello"))
    }

    @Test("a rename is reported as one file with both paths")
    func renamedFileInCommit() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.git(["mv", "src/a.txt", "src/a renamed.txt"])
        try await fixture.git(["commit", "--quiet", "--message", "rename a"])

        let history = try await fixture.client.log(worktree: fixture.repository, limit: 3)
        let head = try #require(history.first)
        let detail = try await fixture.client.commitDetail(worktree: fixture.repository, hash: head.hash)

        let renamed = try #require(detail.files.first { $0.status == .renamed })
        #expect(renamed.path == "src/a renamed.txt")
        #expect(renamed.originalPath == "src/a.txt")

        let diff = try await fixture.client.commitDiff(
            worktree: fixture.repository,
            hash: head.hash,
            path: "src/a renamed.txt"
        )
        #expect(diff.contains("rename") || diff.contains("a renamed.txt"))
    }

    @Test("inspecting a missing commit is a Git failure")
    func missingCommitInspection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        await #expect(throws: GitError.self) {
            try await fixture.client.commitDetail(
                worktree: fixture.repository,
                hash: "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
            )
        }
    }

    @Test("commit hooks run, so a rejecting pre-commit hook fails the commit")
    func commitHooksAreNotBypassed() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        let hook = fixture.repository.appendingPathComponent(".git/hooks/pre-commit")
        try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

        try fixture.write("hello\nchanged\n", to: "README.md")
        try await fixture.client.stage(worktree: fixture.repository, paths: ["README.md"])

        await #expect(throws: GitError.self) {
            _ = try await fixture.client.commit(worktree: fixture.repository, message: "should be rejected")
        }
    }

    @Test("a merge conflict is surfaced as unmerged status entries")
    func mergeConflictStatus() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        try await fixture.git(["checkout", "--quiet", "-b", "other"])
        try fixture.write("theirs\n", to: "README.md")
        try await fixture.git(["commit", "--quiet", "--all", "--message", "theirs"])

        try await fixture.git(["checkout", "--quiet", "main"])
        try fixture.write("ours\n", to: "README.md")
        try await fixture.git(["commit", "--quiet", "--all", "--message", "ours"])

        // The merge itself exits non-zero on conflict, which is expected here.
        _ = try? await fixture.git(["merge", "other"])

        let status = try await fixture.client.statusSummary(worktree: fixture.repository)
        let conflict = try #require(status.conflicts.first)
        #expect(conflict.path == "README.md")
        #expect(conflict.rawXY == "UU")
        #expect(conflict.conflictDescription == "both modified")
    }

    @Test("a failing command reports its exit code, stderr and the command line")
    func failureDetail() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        do {
            try await fixture.client.checkout(worktree: fixture.repository, branch: "does-not-exist")
            Issue.record("checkout of a missing branch should have failed")
        } catch let error as GitError {
            let failure = try #require(error.failure)
            #expect(failure.exitCode != 0)
            #expect(failure.commandLine.contains("switch --no-guess -- does-not-exist"))
            #expect(!failure.message.isEmpty)
        }
    }

    @Test("dirtiness is detected for the sidebar indicator")
    func dirtyDetection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }

        #expect(try await fixture.client.isDirty(worktree: fixture.repository) == false)
        try fixture.write("hello\nchanged\n", to: "README.md")
        #expect(try await fixture.client.isDirty(worktree: fixture.repository) == true)
    }
}

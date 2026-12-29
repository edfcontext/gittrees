import Darwin
import Foundation

/// The single place where Git argument vectors are constructed.
///
/// Views and view models call these methods; they never see or supply raw Git
/// arguments. Every method takes a repository or worktree URL, which becomes the
/// process working directory and therefore decides which worktree Git acts on.
public final class GitClient: Sendable {
    private let runner: any GitRunning

    public init(runner: any GitRunning = GitProcessRunner()) {
        self.runner = runner
    }

    // MARK: - Repository discovery

    /// Resolves any directory inside a repository — including a linked worktree — to the
    /// repository it belongs to.
    ///
    /// This is what keeps sibling worktrees from appearing as unrelated repositories:
    /// the identity is the shared git directory, and the main worktree is always the
    /// first record `git worktree list` reports.
    public func discoverRepository(at directory: URL) async throws -> Repository {
        try await discoverRepositoryAndWorktree(at: directory).repository
    }

    /// Also returns the root of the checkout or bare repository containing `directory`.
    func discoverRepositoryAndWorktree(at directory: URL) async throws -> (repository: Repository, openedRoot: URL) {
        let topLevel = try? await run(["rev-parse", "--is-inside-work-tree", "--show-toplevel"], in: directory)
        let insideMarker = "true\n".utf8
        let worktreeRoot = topLevel.flatMap { result -> URL? in
            guard result.stdout.starts(with: insideMarker) else { return nil }
            let path = decodePath(result.stdout.dropFirst(insideMarker.count))
            guard !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        if worktreeRoot == nil {
            let bare = try? await run(["rev-parse", "--is-bare-repository"], in: directory)
            guard bare?.trimmedStdout == "true" else {
                throw GitError.notARepository(path: directory.path)
            }
        }

        let commonDirResult = try await run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"],
            in: directory
        )
        let commonDir = decodePath(commonDirResult.stdout)
        guard !commonDir.isEmpty else {
            throw GitError.notARepository(path: directory.path)
        }

        let entries = try await worktrees(repository: directory)
        let main = entries.first
        let mainPath = main?.path ?? URL(fileURLWithPath: commonDir).deletingLastPathComponent()

        let repository = Repository(
            mainWorktreePath: mainPath,
            commonGitDir: URL(fileURLWithPath: commonDir),
            isBare: worktreeRoot == nil || (main?.isBare ?? false)
        )
        return (repository, worktreeRoot ?? mainPath)
    }

    private func decodePath(_ output: Data) -> String {
        // Remove Git's terminating LF. The path may itself end in whitespace.
        let pathBytes = output.last == 0x0A ? output.dropLast() : output
        return String(decoding: pathBytes, as: UTF8.self)
    }

    /// Runs `git init` in an existing directory.
    ///
    /// The initial branch name is deliberately not forced: Git takes it from the user's
    /// `init.defaultBranch` configuration, exactly as `git init` on the command line
    /// would. Re-running it on an existing repository is safe — Git reinitialises rather
    /// than discarding anything — but callers should only reach here after
    /// `discoverRepository` has said the directory is not in a repository.
    public func initializeRepository(at directory: URL) async throws {
        _ = try await run(["init"], in: directory)
    }

    /// Creates `directory`, runs `git init` in it, and adds a remote.
    ///
    /// The folder must not already exist: this is a new workspace, not the "init an
    /// existing folder" offer that `initializeRepository` covers.
    public func createWorkspace(at directory: URL, remoteName: String, remoteURL: String) async throws {
        let path = directory.path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
            throw GitError.couldNotCreateDirectory(
                path: path,
                reason: isDirectory.boolValue
                    ? "the directory already exists"
                    : "a file already exists at that path"
            )
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw GitError.couldNotCreateDirectory(path: path, reason: error.localizedDescription)
        }
        try await initializeRepository(at: directory)
        try await addRemote(repository: directory, name: remoteName, url: remoteURL)
    }

    // MARK: - Worktrees

    public func worktrees(repository: URL) async throws -> [Worktree] {
        let result = try await run(["worktree", "list", "--porcelain", "-z"], in: repository)
        return try WorktreeParser.parse(result.stdout)
    }

    /// Attach an existing branch without letting worktree add reinterpret its short name.
    public func createWorktree(
        repository: URL,
        path: URL,
        checkingOut branch: String
    ) async throws {
        try await validateReferenceName(branch, prefix: RefName.localPrefix, in: repository)
        let ref = RefName.localPrefix + branch
        let commit = try await run(["show-ref", "--verify", "--hash", "--", ref], in: repository).trimmedStdout
        let pathExisted = FileManager.default.fileExists(atPath: path.path)

        // Start from the exact local commit. Run checkout hooks only for the final switch.
        _ = try await run(
            ["-c", "core.hooksPath=/dev/null", "worktree", "add", "--detach", "--", path.path, commit],
            in: repository
        )
        do {
            try await checkout(worktree: path, branch: branch)
        } catch {
            let checkoutError = error
            let cleanup: String?
            do {
                let head = try await run(
                    ["symbolic-ref", "--quiet", "HEAD"], in: path, acceptableExitCodes: [0, 1]
                )
                let status = try await run(
                    ["status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching"], in: path
                )
                if head.exitCode == 0 || !status.stdout.isEmpty {
                    cleanup = "The worktree was kept because it has an attached branch or local changes."
                } else {
                    try await removeWorktree(repository: repository, path: path)
                    if pathExisted {
                        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
                    }
                    cleanup = nil
                }
            } catch {
                cleanup = error.localizedDescription
            }
            if let cleanup {
                throw GitError.worktreeCheckoutIncomplete(
                    path: path.path, reason: checkoutError.localizedDescription, cleanup: cleanup
                )
            }
            throw checkoutError
        }
    }

    /// `git worktree add -b <newBranch> <path> [<startPoint>]` — branch and worktree at once.
    public func createWorktree(
        repository: URL,
        path: URL,
        newBranch: String,
        startingAt startPoint: String?
    ) async throws {
        var arguments = ["worktree", "add"]
        // Explicit tracking must work even with branch.autoSetupMerge disabled.
        if let startPoint, startPoint.hasPrefix(RefName.remotePrefix) {
            arguments.append("--track")
        }
        arguments += ["-b", newBranch, path.path]
        if let startPoint, !startPoint.isEmpty {
            arguments.append(startPoint)
        }
        _ = try await run(arguments, in: repository)
    }

    /// `git worktree add --detach <path> <commit>`.
    public func createDetachedWorktree(repository: URL, path: URL, at commit: String) async throws {
        _ = try await run(["worktree", "add", "--detach", path.path, commit], in: repository)
    }

    /// `git worktree remove [--force] <path>`. Force is never the default: the caller
    /// must have checked for local changes and asked the user.
    public func removeWorktree(repository: URL, path: URL, force: Bool = false) async throws {
        var arguments = ["worktree", "remove"]
        if force { arguments.append("--force") }
        arguments.append(path.path)
        _ = try await run(arguments, in: repository)
    }

    public func lockWorktree(repository: URL, path: URL, reason: String?) async throws {
        var arguments = ["worktree", "lock"]
        if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            arguments.append(contentsOf: ["--reason", reason])
        }
        arguments.append(path.path)
        _ = try await run(arguments, in: repository)
    }

    public func unlockWorktree(repository: URL, path: URL) async throws {
        _ = try await run(["worktree", "unlock", path.path], in: repository)
    }

    /// `git worktree prune` — drops administrative records for worktrees whose
    /// directories are gone. Never touches files on disk.
    public func pruneWorktrees(repository: URL) async throws -> String {
        let result = try await run(["worktree", "prune", "--verbose"], in: repository)
        return result.stdoutText + result.stderrText
    }

    // MARK: - Branches

    /// `%00` is `for-each-ref`'s escape for a literal NUL byte, giving the same
    /// unambiguous field separation that `-z` provides elsewhere.
    static let branchFormat = [
        "%(refname)",
        "%(objectname)",
        "%(upstream)",
        "%(upstream:track,nobracket)",
        "%(worktreepath)",
        "%(HEAD)"
    ].joined(separator: "%00")

    public func branches(repository: URL) async throws -> [Branch] {
        let result = try await run(
            [
                "for-each-ref",
                "--format=\(Self.branchFormat)",
                "refs/heads",
                "refs/remotes"
            ],
            in: repository
        )
        return try BranchParser.parse(result.stdout)
    }

    /// Read existing remote HEAD aliases without contacting any server. A preferred
    /// remote wins, followed by origin and then the other remotes in name order.
    public func defaultBranch(repository: URL, preferredRemote: String? = nil) async throws -> GitDefaultBranch? {
        let result = try await run(
            ["for-each-ref", "--format=%(refname)%00%(symref)", "refs/remotes"], in: repository
        )
        var defaults: [String: GitDefaultBranch] = [:]
        for line in result.stdoutText.split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[0].hasSuffix("/HEAD") else { continue }
            let remote = String(fields[0].dropFirst(RefName.remotePrefix.count).dropLast(5))
            let prefix = RefName.remotePrefix + remote + "/"
            guard fields[1].hasPrefix(prefix) else { continue }
            defaults[remote] = GitDefaultBranch(localRef: RefName.localPrefix + fields[1].dropFirst(prefix.count),
                                                remoteRef: String(fields[1]))
        }
        let order = [preferredRemote, "origin"].compactMap { $0 } + defaults.keys.sorted()
        return order.compactMap { defaults[$0] }.first
    }

    /// The short name of the branch checked out in `worktree`, or nil when detached.
    public func currentBranch(worktree: URL) async throws -> String? {
        let result = try await run(
            ["symbolic-ref", "--quiet", "--short", "HEAD"],
            in: worktree,
            acceptableExitCodes: [0, 1]
        )
        let name = result.trimmedStdout
        return name.isEmpty ? nil : name
    }

    /// True when the repository has at least one commit. Guards operations that
    /// cannot work on an unborn HEAD.
    public func hasCommits(worktree: URL) async throws -> Bool {
        let result = try await run(
            ["rev-parse", "--verify", "--quiet", "HEAD"],
            in: worktree,
            acceptableExitCodes: [0, 1]
        )
        return result.exitCode == 0 && !result.trimmedStdout.isEmpty
    }

    /// Switch to an existing local branch, with remote guessing and detached checkout disabled.
    ///
    /// Git refuses when the branch is already checked out elsewhere; that refusal is
    /// surfaced as a normal error rather than worked around.
    public func checkout(worktree: URL, branch: String) async throws {
        _ = try await run(["switch", "--no-guess", "--", branch], in: worktree)
    }

    /// Creates and checks out a local branch at this worktree's current HEAD.
    public func createAndCheckoutBranch(worktree: URL, name: String) async throws {
        try await validateReferenceName(name, prefix: RefName.localPrefix, in: worktree)
        _ = try await run(["switch", "--no-track", "--create", name], in: worktree)
    }

    /// Creates a local branch that tracks a remote branch, then checks it out.
    /// Passing a remote-tracking ref directly to `git checkout` would leave HEAD
    /// detached, which is surprising for the app's "Checkout in Main Worktree" action.
    public func checkoutTrackingBranch(
        worktree: URL,
        localBranch: String,
        remoteRef: String
    ) async throws {
        _ = try await run(
            ["switch", "--track", "--create", localBranch, "--", remoteRef],
            in: worktree
        )
    }

    /// Deletes a local branch. Git checks merge status unless force was explicitly
    /// requested, and always refuses branches checked out in any worktree.
    public func deleteBranch(repository: URL, name: String, force: Bool = false) async throws {
        _ = try await run(["branch", force ? "-D" : "-d", "--", name], in: repository)
    }

    /// Creates a local branch at the selected commit, without checking it out or
    /// creating a worktree. Existing branches are never moved.
    public func createBranch(repository: URL, name: String, at commit: String) async throws {
        try await validateReferenceName(name, prefix: RefName.localPrefix, in: repository)
        let hash = try await referenceCommit(commit, in: repository)
        _ = try await run(["branch", "--no-track", "--", name, hash], in: repository)
    }

    /// Creates a local tag. A message makes it annotated; otherwise it is lightweight.
    /// No force, signing prompt, checkout or push is involved.
    public func createTag(repository: URL, name: String, at commit: String, message: String = "") async throws {
        try await validateReferenceName(name, prefix: RefName.tagPrefix, in: repository)
        let hash = try await referenceCommit(commit, in: repository)
        var arguments = ["tag", "--no-sign"]
        if !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            arguments += ["--annotate", "--message", message]
        }
        arguments += ["--", name, hash]
        _ = try await run(arguments, in: repository)
    }

    private func validateReferenceName(_ name: String, prefix: String, in repository: URL) async throws {
        // Validate the full ref rather than using --branch, which can expand @{-1}
        // into the previously checked-out branch instead of validating the input.
        guard !name.isEmpty, !name.hasPrefix("-") else {
            throw GitError.invalidReferenceName(name: name)
        }
        let result = try await run(
            ["check-ref-format", prefix + name], in: repository, acceptableExitCodes: [0, 1]
        )
        guard result.exitCode == 0 else { throw GitError.invalidReferenceName(name: name) }
    }

    private func referenceCommit(_ commit: String, in repository: URL) async throws -> String {
        try await run(
            ["rev-parse", "--verify", "--end-of-options", "\(commit)^{commit}"], in: repository
        ).trimmedStdout
    }

    // MARK: - Identity

    /// Reads both the resolved and the repository-local commit identity.
    ///
    /// `git config --get` exits 1 when a key is unset, which is a normal answer here
    /// rather than a failure.
    public func identity(directory: URL) async throws -> GitIdentity {
        async let name = configValue(["--get", "user.name"], in: directory)
        async let email = configValue(["--get", "user.email"], in: directory)
        async let localName = configValue(["--local", "--get", "user.name"], in: directory)
        async let localEmail = configValue(["--local", "--get", "user.email"], in: directory)

        return try await GitIdentity(
            name: name,
            email: email,
            localName: localName,
            localEmail: localEmail
        )
    }

    /// Pins the identity on the repository with `git config --local`.
    ///
    /// `--local` config lives in the shared git directory, so this applies to every
    /// worktree of the repository. Passing nil for a field unsets it, letting the
    /// global configuration show through again.
    public func setLocalIdentity(repository: URL, name: String?, email: String?) async throws {
        try await setLocalConfig(key: "user.name", value: name, in: repository)
        try await setLocalConfig(key: "user.email", value: email, in: repository)
    }

    private func setLocalConfig(key: String, value: String?, in directory: URL) async throws {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            _ = try await run(["config", "--local", key, trimmed], in: directory)
        } else {
            // `--unset` exits 5 when the key was not set, which is the desired end state.
            _ = try await run(
                ["config", "--local", "--unset", key],
                in: directory,
                acceptableExitCodes: [0, 5]
            )
        }
    }

    private func configValue(_ arguments: [String], in directory: URL) async throws -> String? {
        let result = try await run(
            ["config"] + arguments,
            in: directory,
            acceptableExitCodes: [0, 1]
        )
        guard result.exitCode == 0 else { return nil }
        let value = result.trimmedStdout
        return value.isEmpty ? nil : value
    }

    // MARK: - Status

    /// Spec-shaped accessor returning only the changed paths.
    public func status(worktree: URL) async throws -> [FileChange] {
        try await statusSummary(worktree: worktree).changes
    }

    /// Full status including the branch headers used by the detail header bar.
    public func statusSummary(worktree: URL) async throws -> WorktreeStatus {
        let result = try await run(
            [
                "--no-optional-locks",
                "status",
                "--porcelain=v2",
                "-z",
                "--branch",
                "--untracked-files=all"
            ],
            in: worktree
        )
        return try StatusParser.parse(result.stdout)
    }

    /// A cheap dirtiness check for the sidebar indicators.
    ///
    /// Uses `--untracked-files=normal` so a large untracked directory costs one entry
    /// rather than a full walk, and stops caring past the first change.
    public func isDirty(worktree: URL) async throws -> Bool {
        let result = try await run(
            [
                "--no-optional-locks",
                "status",
                "--porcelain=v2",
                "-z",
                "--untracked-files=normal"
            ],
            in: worktree
        )
        return !result.stdout.isEmpty
    }

    /// Returns the sidebar's dirty flag and an inexpensive estimate of when this
    /// worktree was last active.
    ///
    /// The status uses Git's shallow untracked-directory mode so loading a repository
    /// with several worktrees does not recursively walk every untracked build tree.
    /// Existing changed files contribute their modification dates; the worktree root
    /// covers creation and top-level additions/removals; and the HEAD committer date
    /// gives clean worktrees a useful baseline.
    public func worktreeActivity(worktree: URL) async throws -> WorktreeActivity {
        async let statusResult = run(
            [
                "--no-optional-locks",
                "status",
                "--porcelain=v2",
                "-z",
                "--untracked-files=normal"
            ],
            in: worktree
        )
        async let commitResult = run(
            ["log", "-1", "--format=%cI"],
            in: worktree,
            acceptableExitCodes: [0, 128]
        )

        let (statusOutput, commitOutput) = try await (statusResult, commitResult)
        let status = try StatusParser.parse(statusOutput.stdout)
        var dates = status.changes.compactMap { change in
            modificationDate(for: change.path, in: worktree)
        }
        if let rootDate = modificationDate(at: worktree) {
            dates.append(rootDate)
        }
        if commitOutput.exitCode == 0,
           let commitDate = ISO8601DateFormatter().date(from: commitOutput.trimmedStdout) {
            dates.append(commitDate)
        }

        return WorktreeActivity(isDirty: !status.changes.isEmpty, lastActivityAt: dates.max())
    }

    private func modificationDate(for relativePath: String, in worktree: URL) -> Date? {
        let root = worktree.standardizedFileURL
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else {
            return nil
        }
        return modificationDate(at: candidate)
    }

    private func modificationDate(at url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    // MARK: - Conflict resolution

    /// A multi-step Git operation that a conflict interrupted, so callers can abort the
    /// right one and map "mine"/"theirs" correctly (rebase swaps the two sides).
    public enum InProgressOperation: Sendable, Equatable {
        case none
        case merge
        case rebase
    }

    /// Which side of a conflict to take. In the index of an unmerged file, `ours` is
    /// stage 2 and `theirs` is stage 3 — present whenever the file is unmerged, so this
    /// works during a merge, a rebase, or a stash apply alike.
    public enum ConflictSide: Sendable {
        case ours
        case theirs

        var flag: String {
            switch self {
            case .ours: "--ours"
            case .theirs: "--theirs"
            }
        }

        var indexStage: Int { self == .ours ? 2 : 3 }
    }

    /// What long-running operation, if any, a conflict is currently part of.
    ///
    /// `MERGE_HEAD` and the `rebase-*` directories live in the *per-worktree* git dir, so
    /// this is asked in the worktree itself, not the shared common dir. A stash-apply
    /// conflict is neither — it reports `.none`, and there is nothing to abort.
    public func inProgressOperation(worktree: URL) async throws -> InProgressOperation {
        let mergeHead = try await run(
            ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"],
            in: worktree,
            acceptableExitCodes: [0, 1]
        )
        if mergeHead.exitCode == 0 { return .merge }

        let gitDir = try await run(["rev-parse", "--absolute-git-dir"], in: worktree).trimmedStdout
        guard !gitDir.isEmpty else { return .none }
        let base = URL(fileURLWithPath: gitDir)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: base.appendingPathComponent("rebase-merge").path)
            || fileManager.fileExists(atPath: base.appendingPathComponent("rebase-apply").path) {
            return .rebase
        }
        return .none
    }

    /// Resolves one conflicted path by taking a whole side, then staging it so the entry
    /// is no longer unmerged. Reads the chosen stage from the index, so it needs no
    /// in-progress merge.
    public func resolveConflict(worktree: URL, path: String, keeping side: ConflictSide) async throws {
        let stages = try await conflictStages(worktree: worktree, path: path)
        if stages.contains(side.indexStage) {
            _ = try await run(["--literal-pathspecs", "checkout", side.flag, "--", path], in: worktree)
            try await stage(worktree: worktree, paths: [path])
        } else {
            try await stageConflictDeletion(worktree: worktree, path: path)
        }
    }

    /// Resolves one conflicted path by restoring the branch's committed version (`HEAD`),
    /// discarding both conflicting sides for that file, then staging it.
    public func discardConflict(worktree: URL, path: String) async throws {
        _ = try await conflictStages(worktree: worktree, path: path)
        if try await pathsInHead(worktree: worktree, paths: [path]).contains(path) {
            _ = try await run(
                ["--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--", path],
                in: worktree
            )
        } else {
            try await stageConflictDeletion(worktree: worktree, path: path)
        }
    }

    private func conflictStages(worktree: URL, path: String) async throws -> Set<Int> {
        let result = try await run(["--literal-pathspecs", "ls-files", "--unmerged", "-z", "--", path], in: worktree)
        let stages = Set(result.stdoutText.split(separator: "\0").compactMap { entry -> Int? in
            let fields = entry.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, fields[1].utf8.elementsEqual(path.utf8) else { return nil }
            return fields[0].split(separator: " ").last.flatMap { Int($0) }
        })
        guard !stages.isEmpty else { throw GitError.conflictSelectionChanged(path) }
        return stages
    }

    private func stageConflictDeletion(worktree: URL, path: String) async throws {
        _ = try await run(["--literal-pathspecs", "rm", "--force", "--", path], in: worktree)
    }

    /// Aborts the in-progress merge or rebase, returning the worktree to the branch as it
    /// was before it started. Nothing to do when no such operation is running.
    public func abortInProgressOperation(worktree: URL, operation: InProgressOperation) async throws {
        switch operation {
        case .merge:
            _ = try await run(["merge", "--abort"], in: worktree)
        case .rebase:
            _ = try await run(["rebase", "--abort"], in: worktree)
        case .none:
            break
        }
    }

    /// `git rebase --continue` — finishes the step whose conflicts have just been resolved.
    ///
    /// Only a rebase needs this. A merge is completed by committing, which the Commit box
    /// already does, but `git commit` does not advance a rebase: without `--continue` a
    /// fully resolved rebase could only be abandoned.
    ///
    /// `GIT_EDITOR=true` keeps Git from opening an editor for the commit message and
    /// blocking forever on a UI that has no terminal attached.
    @discardableResult
    public func continueRebase(worktree: URL) async throws -> String {
        let result = try await run(
            ["rebase", "--continue"],
            in: worktree,
            environmentOverrides: ["GIT_EDITOR": "true"]
        )
        return result.stdoutText + result.stderrText
    }

    /// `git rebase --skip` — drops the commit being replayed and moves to the next one.
    @discardableResult
    public func skipRebaseCommit(worktree: URL) async throws -> String {
        let result = try await run(
            ["rebase", "--skip"],
            in: worktree,
            environmentOverrides: ["GIT_EDITOR": "true"]
        )
        return result.stdoutText + result.stderrText
    }

    // MARK: - Ignore rules

    /// The parts of an ignore preview that do not depend on the candidate rule.
    ///
    /// The untracked list and the global excludes are the same for every pattern the user
    /// tries against one worktree, and `--untracked-files=all` is a full directory walk —
    /// the expensive half of the preview. Capturing them once lets each pattern change pay
    /// for a single walk rather than two. It is a snapshot: valid only while the working
    /// tree is unchanged, which is exactly the life of the modal that reuses it.
    public struct IgnorePreviewBaseline: Sendable {
        let worktree: URL
        let untracked: [String]
        let globalExcludes: String
    }

    /// Captures the invariant half of an ignore preview for `worktree`.
    public func ignorePreviewBaseline(worktree: URL) async throws -> IgnorePreviewBaseline {
        IgnorePreviewBaseline(
            worktree: worktree,
            untracked: try await untrackedPaths(worktree: worktree, excludesFile: nil),
            globalExcludes: await globalExcludes(worktree: worktree)
        )
    }

    /// The currently untracked paths that `pattern` would hide.
    ///
    /// Git's ignore matching has enough corners — anchoring, `**`, character classes,
    /// directory-only rules — that reimplementing it here would eventually disagree with
    /// the file GitTrees is about to write. Instead Git is asked for the untracked list
    /// twice: once as it stands, and once with the candidate rule added. Whatever
    /// disappears between the two is exactly what the rule catches.
    ///
    /// The second run points `core.excludesFile` at a copy of the user's own global
    /// excludes with the pattern appended, because that setting replaces the global file
    /// rather than adding to it — without the copy, the comparison would also be
    /// measuring the loss of every rule the user already has.
    public func pathsHidden(byIgnorePattern pattern: String, worktree: URL) async throws -> [String] {
        let baseline = try await ignorePreviewBaseline(worktree: worktree)
        return try await pathsHidden(byIgnorePattern: pattern, baseline: baseline)
    }

    /// `pathsHidden` against a captured baseline, so the untracked walk is done once and
    /// only the "with the rule" walk runs per pattern.
    public func pathsHidden(
        byIgnorePattern pattern: String,
        baseline: IgnorePreviewBaseline
    ) async throws -> [String] {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !baseline.untracked.isEmpty else { return [] }

        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("gittrees-ignore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let candidate = directory.appendingPathComponent("rule", isDirectory: false)
        try (baseline.globalExcludes + "\n" + trimmed + "\n")
            .write(to: candidate, atomically: true, encoding: .utf8)

        let after = Set(try await untrackedPaths(worktree: baseline.worktree, excludesFile: candidate))
        return baseline.untracked.filter { !after.contains($0) }
    }

    /// The contents of the excludes file Git is currently applying on top of every
    /// repository, or an empty string when there is none to find.
    private func globalExcludes(worktree: URL) async -> String {
        let configured = try? await configValue(["--get", "core.excludesFile"], in: worktree)
        let path: String
        if let configured, !configured.isEmpty {
            path = (configured as NSString).expandingTildeInPath
        } else {
            // Git's default when the setting is absent.
            let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
                ?? (("~/.config" as NSString).expandingTildeInPath)
            path = base + "/git/ignore"
        }
        return (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    private func untrackedPaths(worktree: URL, excludesFile: URL?) async throws -> [String] {
        var arguments: [String] = []
        if let excludesFile {
            arguments += ["-c", "core.excludesFile=\(excludesFile.path)"]
        }
        arguments += [
            "--no-optional-locks",
            "status",
            "--porcelain=v2",
            "-z",
            "--untracked-files=all"
        ]
        let result = try await run(arguments, in: worktree)
        return try StatusParser.parse(result.stdout)
            .changes
            .filter { $0.kind == .untracked }
            .map(\.path)
    }

    // MARK: - Stash

    /// The stash stack, newest first, for a repository. `refs/stash` is shared by every
    /// worktree, so this is repository-wide rather than per-worktree.
    public func stashes(repository: URL) async throws -> [Stash] {
        let result = try await run(
            ["stash", "list", "-z", "--format=\(StashParser.format)"],
            in: repository
        )
        return try StashParser.parse(result.stdout)
    }

    /// `git stash show -p <commit>` — the patch a stash would apply, including any
    /// untracked files it captured. Addressed by commit so a shifting selector cannot
    /// point the diff at the wrong entry.
    public func stashDiff(repository: URL, commit: String, contextLines: Int = 3) async throws -> String {
        let result = try await run(
            ["stash", "show", "--include-untracked", "-p", "-U\(contextLines)", commit],
            in: repository
        )
        return result.stdoutText
    }

    public func stashDiffPreview(repository: URL, commit: String, contextLines: Int = 3) async throws -> StashDiffPreview {
        let preview = try StashDiffPreview()
        // Git writes the patch directly so neither the runner nor the viewer needs
        // to allocate storage for the entire diff in memory.
        _ = try await run(
            ["stash", "show", "--include-untracked", "-p", "-U\(contextLines)",
             "--output=\(preview.patchURL.path)", commit],
            in: repository
        )
        return preview
    }

    /// `git stash push`, returning the commit published by this invocation, or nil if it was a no-op.
    public func stashPush(
        worktree: URL,
        message: String,
        includeUntracked: Bool = true
    ) async throws -> String? {
        var arguments = ["stash", "push"]
        if includeUntracked { arguments.append("--include-untracked") }
        arguments += ["--message", message]

        // Capture the update from Git itself. Reading the shared ref afterward can
        // observe another worktree's push, and a transfer marker would change the saved message.
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("gittrees-stash-\(UUID())")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let traceURL = directory.appendingPathComponent("refs-trace")
        let result = try await run(arguments, in: worktree, environmentOverrides: [
            "GIT_TRACE_REFS": traceURL.path,
            "GIT_TRACE_BARE": "1",
            "LC_ALL": "C"
        ])
        if result.trimmedStdout == "No local changes to save" { return nil }

        // Git's ref trace is diagnostic output. Require exactly one successful
        // stash transaction and treat missing or ambiguous output as an error.
        let update = #/(?m)^transaction \{\n0: refs\/stash \S+ -> ([0-9a-f]{40}|[0-9a-f]{64}) \([^\n]*\n\}\nfinish: 0$/#
        guard let trace = try? Data(contentsOf: traceURL) else {
            throw GitError.stashCreationUnidentified
        }
        let matches = String(decoding: trace, as: UTF8.self).matches(of: update)
        guard matches.count == 1, let commit = matches.first?.1, commit.contains(where: { $0 != "0" }) else {
            throw GitError.stashCreationUnidentified
        }
        return String(commit)
    }

    /// Give temporary stashes a unique message so concurrent pushes cannot make a
    /// transfer apply or clean up another worktree's stash.
    func stashPushForTransfer(worktree: URL, message: String) async throws -> String? {
        let marker = "[\(UUID().uuidString)]"
        let pushed = try await run(
            ["stash", "push", "--include-untracked", "--message", "\(message) \(marker)"], in: worktree
        )
        let result = try await run(["stash", "list", "--format=%H%x00%gs"], in: worktree)
        for record in result.stdoutText.split(separator: "\n") {
            let fields = record.split(separator: "\0", maxSplits: 1)
            if fields.count == 2, fields[1].hasSuffix(marker) { return String(fields[0]) }
        }
        if pushed.stdoutText.contains(marker) { throw GitError.stashTransferUnavailable }
        return nil
    }

    /// `git stash apply [--index] <commit>` — restores a stash into `worktree`.
    ///
    /// `restoringIndex` reproduces which files were staged. Git refuses it in cases it
    /// cannot represent, so the caller is expected to fall back to a plain apply.
    public func stashApply(worktree: URL, stash: String, restoringIndex: Bool) async throws {
        var arguments = ["stash", "apply"]
        if restoringIndex { arguments.append("--index") }
        arguments.append(stash)
        _ = try await run(arguments, in: worktree)
    }

    /// Remove a reflog entry by commit while holding the same lock Git uses to modify it.
    public func stashDrop(repository: URL, commit: String) async throws {
        let storage = try await run(
            ["config", "--get", "extensions.refStorage"], in: repository, acceptableExitCodes: [0, 1]
        ).trimmedStdout
        guard storage.isEmpty || storage == "files" else { throw GitError.unsafeStashDeletion }
        let directory = try await run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: repository
        ).trimmedStdout
        try Task.checkCancellation()
        try StashReflog.remove(commit: commit, from: URL(fileURLWithPath: directory, isDirectory: true))
    }

    /// The `stash@{n}` selector currently pointing at `commit`, or nil if it is gone.
    ///
    /// One line per entry, two space-separated fields. Neither a hash nor a reflog
    /// selector can contain a space or a newline, so this needs none of the NUL
    /// separation the path-carrying commands do.
    public func stashSelector(repository: URL, forCommit commit: String) async throws -> String? {
        let result = try await run(["stash", "list", "--format=%H %gd"], in: repository)
        for line in result.stdoutText.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1)
            guard fields.count == 2, fields[0] == commit else { continue }
            return String(fields[1])
        }
        return nil
    }

    /// The commit `HEAD` resolves to, used as the start point that guarantees a stash
    /// applies cleanly in a freshly created worktree.
    public func headCommit(worktree: URL) async throws -> String? {
        let result = try await run(
            ["rev-parse", "--verify", "--quiet", "HEAD"],
            in: worktree,
            acceptableExitCodes: [0, 1]
        )
        let value = result.trimmedStdout
        return value.isEmpty ? nil : value
    }

    // MARK: - Staging

    /// Stages whole files. Hunk and line staging are deliberately out of scope.
    public func stage(worktree: URL, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        _ = try await run(["--literal-pathspecs", "add", "--"] + paths, in: worktree)
    }

    public func unstage(worktree: URL, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        if try await hasCommits(worktree: worktree) {
            _ = try await run(["--literal-pathspecs", "restore", "--staged", "--"] + paths, in: worktree)
        } else {
            // Before the first commit there is no HEAD to restore from; removing the
            // path from the index is the equivalent operation.
            _ = try await run(["--literal-pathspecs", "rm", "--cached", "--quiet", "--"] + paths, in: worktree)
        }
    }

    // MARK: - Diff

    /// Unified diff of everything currently in the index (`git diff --cached`).
    ///
    /// This is the raw text provided to the local commit-subject drafter. Three context
    /// lines give Apple Intelligence enough surrounding code to interpret additions.
    public func stagedDiff(worktree: URL, contextLines: Int = 3) async throws -> String {
        let result = try await run(
            ["diff", "--cached", "--no-color", "--no-ext-diff", "-U\(contextLines)"],
            in: worktree
        )
        return result.stdoutText
    }

    /// Unified diff for one path. `staged` selects `--cached` (index vs HEAD) instead of
    /// the working tree vs index comparison.
    public func diff(worktree: URL, path: String, staged: Bool, contextLines: Int = 3) async throws -> String {
        var arguments = ["--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "-U\(contextLines)"]
        if staged { arguments.append("--cached") }
        arguments.append(contentsOf: ["--", path])
        let result = try await run(arguments, in: worktree)
        return result.stdoutText
    }

    /// Diff for an untracked file. `git diff` ignores untracked paths, so the file is
    /// compared against an empty one; exit code 1 simply means "differences found".
    public func diffUntracked(worktree: URL, path: String) async throws -> String {
        let result = try await run(
            ["diff", "--no-color", "--no-ext-diff", "--no-index", "--", "/dev/null", path],
            in: worktree,
            acceptableExitCodes: [0, 1]
        )
        return result.stdoutText
    }

    // MARK: - Commit

    /// Commits the staged contents of the index.
    ///
    /// The message is passed as an argument rather than through an editor, and no
    /// `--no-verify` is used, so `pre-commit`, `commit-msg` and `post-commit` hooks and
    /// all commit-related configuration behave exactly as they would on the command line.
    public func commit(worktree: URL, message: String, amend: Bool = false) async throws -> String {
        var arguments = ["commit", "--message", message]
        if amend { arguments.append("--amend") }
        let result = try await run(arguments, in: worktree)
        return result.stdoutText + result.stderrText
    }

    /// `git reset --soft HEAD~1` — undoes the last commit but keeps everything it
    /// contained staged, so it can be corrected and committed again. Nothing is lost.
    public func undoLastCommit(worktree: URL) async throws {
        _ = try await run(["reset", "--soft", "HEAD~1"], in: worktree)
    }

    /// Throws away local changes to `paths`, returning each to its committed state.
    ///
    /// A path that exists in `HEAD` is restored from there in *both* the index and the
    /// working tree. A path that does not — a newly added or an untracked file — has no
    /// committed state to go back to, so discarding it means removing it: from the index
    /// when it was staged, and from disk either way.
    public func discardChanges(worktree: URL, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        // Git reports an embedded repository as a single directory entry.
        let root = worktree.resolvingSymlinksInPath().standardizedFileURL
        let files = try paths.map { path in
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }) else {
                throw GitError.unsafeDiscardPath(path)
            }
            let file = root.appendingPathComponent(path)
            let parent = file.deletingLastPathComponent()
            guard parent.resolvingSymlinksInPath().path == parent.path else {
                throw GitError.unsafeDiscardPath(path)
            }
            if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
               attributes[.type] as? FileAttributeType == .typeDirectory {
                throw GitError.unsafeDiscardPath(path)
            }
            return file
        }
        let committed = try await pathsInHead(worktree: worktree, paths: paths)

        let tracked = paths.filter { committed.contains($0) }
        if !tracked.isEmpty {
            _ = try await run(
                ["--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--"] + tracked,
                in: worktree
            )
        }

        for (path, file) in zip(paths, files) where !committed.contains(path) {
            _ = try await run(
                ["--literal-pathspecs", "rm", "--force", "--quiet", "--ignore-unmatch", "--", path],
                in: worktree
            )
            // unlink removes only a file or symlink, even if the path has changed since validation.
            if unlink(file.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func discardChanges(worktree: URL, changes: [FileChange]) async throws {
        let renames = changes.filter { $0.indexStatus == .renamed || $0.worktreeStatus == .renamed }
        var paths = changes.map(\.path)
        if !renames.isEmpty {
            let current = try await statusSummary(worktree: worktree)
            for rename in renames {
                guard let original = rename.originalPath, current.changes.contains(where: {
                    $0.path.utf8.elementsEqual(rename.path.utf8)
                        && $0.originalPath?.utf8.elementsEqual(original.utf8) == true
                        && ($0.indexStatus == .renamed || $0.worktreeStatus == .renamed)
                }) else { throw GitError.renameSelectionChanged(rename.path) }
                // A new file at the old name belongs to a separate change. Restoring
                // the rename must not overwrite it, even if Git ignores that file.
                let originalURL = worktree.appendingPathComponent(original)
                var attributes = stat()
                guard lstat(originalURL.path, &attributes) != 0, errno == ENOENT else {
                    throw GitError.renameSourceOccupied(original)
                }
                if !paths.contains(where: { $0.utf8.elementsEqual(original.utf8) }) {
                    paths.append(original)
                }
            }
        }
        try await discardChanges(worktree: worktree, paths: paths)
    }

    /// Which of `paths` exist in `HEAD`. Empty before the first commit, when `HEAD` does
    /// not resolve and nothing can have a committed state yet.
    private func pathsInHead(worktree: URL, paths: [String]) async throws -> Set<String> {
        guard try await hasCommits(worktree: worktree) else { return [] }
        let result = try await run(
            ["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] + paths,
            in: worktree
        )
        return Set(
            result.stdoutText
                .split(separator: "\0")
                .map(String.init)
                .filter { !$0.isEmpty }
        )
    }

    // MARK: - Remotes

    /// Fetches one remote, or every remote when `remote` is nil.
    public func fetch(worktree: URL, remote: String? = nil, prune: Bool = false) async throws -> String {
        var arguments = ["fetch"]
        if prune { arguments.append("--prune") }
        if let remote, !remote.isEmpty { arguments.append(remote) } else { arguments.append("--all") }
        let result = try await run(arguments, in: worktree)
        return result.stdoutText + result.stderrText
    }

    /// Pulls. With no remote, Git uses the branch's own tracking configuration.
    /// How `git pull` should reconcile a branch that has diverged from its upstream.
    ///
    /// Passed explicitly on every pull so the result does not depend on whether the user
    /// happens to have `pull.rebase` set — an unset one makes modern Git refuse a
    /// divergent pull outright.
    public enum PullStrategy: String, Sendable, CaseIterable {
        case merge
        case rebase
        case fastForwardOnly

        var flag: String {
            switch self {
            case .merge: "--no-rebase"
            case .rebase: "--rebase"
            case .fastForwardOnly: "--ff-only"
            }
        }
    }

    struct PullPlan: Sendable {
        let currentRef: String
        let remote: String
        let sourceRef: String
        let setUpstreamTo: String?
    }

    func pull(worktree: URL, plan: PullPlan, strategy: PullStrategy) async throws -> String {
        if let upstream = plan.setUpstreamTo {
            try await requireCurrentBranch(plan.currentRef, in: worktree)
            let branch = String(plan.currentRef.dropFirst(RefName.localPrefix.count))
            try await setUpstream(worktree: worktree, branch: branch, to: upstream)
        }
        var arguments = strategy == .rebase ? ["-c", "rebase.updateRefs=false"] : []
        // An implicit autostash can conflict on re-apply after Git reports a successful pull.
        // Stash & Pull manages the stash and reports re-apply failures itself.
        arguments += ["pull", strategy.flag, "--no-autostash", "--", plan.remote, plan.sourceRef]
        try await requireCurrentBranch(plan.currentRef, in: worktree)
        let result = try await run(arguments, in: worktree)
        return result.stdoutText + result.stderrText
    }

    /// `git merge <ref>` into the branch checked out in `worktree`.
    ///
    /// `ref` is fully qualified (`refs/heads/x`, `refs/remotes/origin/x`) so a local and a
    /// remote branch of the same short name can never be confused.
    ///
    /// A merge that conflicts exits non-zero and therefore throws, carrying Git's own
    /// "Automatic merge failed; fix conflicts" text. That is deliberate: the caller
    /// refreshes either way, which is what puts the conflicted files in front of the user
    /// to resolve or abort. Letting it throw also means a genuine failure — an unknown ref,
    /// or local changes that would be overwritten — is still reported rather than silently
    /// mistaken for a conflict.
    public func merge(worktree: URL, currentRef: String, ref: String, noFastForward: Bool = false) async throws -> String {
        var arguments = ["merge", "--no-autostash"]
        if noFastForward { arguments.append("--no-ff") }
        arguments.append(ref)
        try await requireCurrentBranch(currentRef, in: worktree)
        let result = try await run(arguments, in: worktree)
        return result.stdoutText + result.stderrText
    }

    /// Replays the current branch onto a fully qualified ref. Keep other branch refs
    /// fixed even if rebase.updateRefs is configured, and require explicit stashing.
    public func rebase(worktree: URL, currentRef: String, onto ref: String) async throws -> String {
        try await requireCurrentBranch(currentRef, in: worktree)
        let result = try await run(
            ["-c", "rebase.updateRefs=false", "rebase", "--no-autostash", ref],
            in: worktree
        )
        return result.stdoutText + result.stderrText
    }

    func requireCurrentBranch(_ ref: String, in worktree: URL) async throws {
        let head = try await run(["symbolic-ref", "--quiet", "HEAD"], in: worktree,
                                 acceptableExitCodes: [0, 1]).trimmedStdout
        guard head == ref else { throw GitError.branchIntegrationSelectionChanged }
    }

    func fetchAndRebase(worktree: URL, currentRef: String, base: Branch) async throws -> String {
        let result = try await run([
            "for-each-ref", "--format=%(refname)%00%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)",
            base.refName
        ], in: worktree)
        let fields = result.stdoutText.split(separator: "\n")
            .map { $0.components(separatedBy: "\0") }
            .first { $0.first == base.refName }
        guard let fields, fields.count == 4, fields[1] == base.upstreamRef,
              fields[1].hasPrefix(RefName.remotePrefix), !fields[2].isEmpty, fields[2] != ".",
              fields[3].hasPrefix(RefName.localPrefix) else {
            throw GitError.branchIntegrationSelectionChanged
        }

        // Request the exact server branch so a deleted upstream cannot leave us using a stale ref.
        let fetch = try await run([
            "fetch", "--no-tags", "--refmap=", "--", fields[2], "+\(fields[3]):\(fields[1])"
        ], in: worktree)
        let output = try await rebase(worktree: worktree, currentRef: currentRef, onto: fields[1])
        return fetch.stdoutText + fetch.stderrText + output
    }

    /// Names the local branch explicitly so a checkout change cannot redirect the update.
    func setUpstream(worktree: URL, branch: String, to ref: String?) async throws {
        let option = ref.map { "--set-upstream-to=\($0)" } ?? "--unset-upstream"
        _ = try await run(["branch", option, "--", branch], in: worktree)
    }

    // A narrow fetch refspec can leave %(upstream) empty even with valid tracking.
    func trackingConfiguration(branch: String, in worktree: URL) async throws -> (remote: String?, ref: String?) {
        let remote = try await configValues("branch.\(branch).remote", in: worktree).last
        let merges = try await configValues("branch.\(branch).merge", in: worktree)
        guard merges.isEmpty || (merges.count == 1 && merges[0].hasPrefix(RefName.localPrefix)
                                && remote != nil) else { throw GitError.pushUpstreamUnavailable }
        return (remote, merges.first)
    }

    struct PushDestination {
        let remote: String
        let ref: String
        let hasUpstream: Bool
    }

    func pushDestination(worktree: URL, sourceRef: String, remote: String?) async throws -> PushDestination {
        guard sourceRef.hasPrefix(RefName.localPrefix) else { throw GitError.pushRequiresBranch }
        let branch = String(sourceRef.dropFirst(RefName.localPrefix.count))
        let tracking = try await trackingConfiguration(branch: branch, in: worktree)
        let name: String
        if let remote, !remote.isEmpty {
            name = remote
        } else {
            name = try await defaultPushRemote(worktree: worktree, branch: branch, trackingRemote: tracking.remote)
        }
        let ref = name == tracking.remote ? tracking.ref ?? sourceRef : sourceRef
        return PushDestination(remote: name, ref: ref, hasUpstream: tracking.ref != nil)
    }

    public func push(
        worktree: URL,
        remote: String? = nil,
        setUpstream: Bool = false,
        expectedBranchRef: String? = nil
    ) async throws -> String {
        let head = try await run(["symbolic-ref", "--quiet", "HEAD"], in: worktree, acceptableExitCodes: [0, 1])
        let sourceRef = head.trimmedStdout
        guard expectedBranchRef == nil || expectedBranchRef == sourceRef else { throw GitError.pushSelectionChanged }
        let target = try await pushDestination(worktree: worktree, sourceRef: sourceRef, remote: remote)
        var arguments = try await branchPushArguments(in: worktree)
        if setUpstream && !target.hasUpstream { arguments.append("--set-upstream") }
        arguments += ["--", target.remote, "\(sourceRef):\(target.ref)"]
        let result = try await run(arguments, in: worktree)
        return result.stdoutText + result.stderrText
    }

    func branchPushArguments(in worktree: URL) async throws -> [String] {
        // Git applies both keys in config order. Pin the mode on the command so a
        // config edit during the push cannot turn it into a submodule-only operation.
        let settings = try await run([
            "config", "--null", "--get-regexp", #"^(push\.recursesubmodules|submodule\.recurse)$"#
        ], in: worktree, acceptableExitCodes: [0, 1])
        let setting = settings.stdoutText.split(separator: "\0").last
        let pushKey = "push.recursesubmodules\n"
        let mode: String
        if let setting, setting.hasPrefix(pushKey) {
            let configured = String(setting.dropFirst(pushKey.count))
            // Check that submodule commits are available before publishing the branch.
            mode = configured == "only" ? "check" : configured
        } else if setting?.hasPrefix("submodule.recurse") == true {
            let recurse = try await run(["config", "--type=bool", "--get", "submodule.recurse"],
                                        in: worktree, acceptableExitCodes: [0, 1])
            mode = recurse.trimmedStdout == "true" ? "on-demand" : "no"
        } else {
            mode = "no"
        }
        return ["push", "--no-follow-tags", "--recurse-submodules=\(mode)"]
    }

    private func defaultPushRemote(worktree: URL, branch: String, trackingRemote: String?) async throws -> String {
        if let remote = try await configValues("branch.\(branch).pushRemote", in: worktree).last { return remote }
        if let remote = try await configValues("remote.pushDefault", in: worktree).last { return remote }
        if let trackingRemote { return trackingRemote }
        let names = try await remoteNames(repository: worktree)
        guard names.count == 1 || names.contains("origin") else {
            throw GitError.unexpectedOutput(reason: "Select a remote before pushing.", arguments: ["push"])
        }
        return names.count == 1 ? names[0] : "origin"
    }

    private func configValues(_ key: String, in worktree: URL) async throws -> [String] {
        let result = try await run(["config", "--null", "--get-all", key], in: worktree, acceptableExitCodes: [0, 1])
        return Array(result.stdoutText.components(separatedBy: "\0").dropLast())
    }

    /// Configured remote names, in Git's order.
    public func remoteNames(repository: URL) async throws -> [String] {
        let result = try await run(["remote"], in: repository)
        return result.stdoutText
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    func pushURLs(remote: String, in worktree: URL) async throws -> [String] {
        try await run(["remote", "get-url", "--push", "--all", "--", remote], in: worktree)
            .stdoutText.split(separator: "\n").map(String.init)
    }

    /// Remotes with their effective fetch and push URLs, for display on the Repository tab and the remote picker.
    public func remotes(repository: URL) async throws -> [Remote] {
        let names = try await remoteNames(repository: repository)
        guard !names.isEmpty else { return [] }

        return try await withThrowingTaskGroup(of: (Int, Remote).self) { group in
            for (index, name) in names.enumerated() {
                group.addTask { [self] in
                    // A remote can exist with no URL configured; that is not an error.
                    let result = try await run(
                        ["remote", "get-url", "--", name],
                        in: repository,
                        acceptableExitCodes: [0, 2, 128]
                    )
                    let url = result.exitCode == 0 ? result.trimmedStdout : ""
                    let endpoints = result.exitCode == 0 ? try await pushURLs(remote: name, in: repository) : []
                    return (index, Remote(name: name, fetchURL: url.isEmpty ? nil : url, pushURLs: endpoints))
                }
            }
            var collected: [(Int, Remote)] = []
            for try await entry in group { collected.append(entry) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// `git remote add <name> <url>`.
    ///
    /// Git validates the name and rejects a duplicate itself (exit 3), so no rule about
    /// what a remote may be called is reimplemented here.
    public func addRemote(repository: URL, name: String, url: String) async throws {
        _ = try await run(["remote", "add", name, url], in: repository)
    }

    /// `git remote set-url <name> <url>` — repoint an existing remote.
    ///
    /// Git rejects an unknown remote itself (exit 2/128), so no "does it exist" check is
    /// reimplemented here. Only the fetch URL is set; a separately configured push URL,
    /// which GitTrees does not create, is left untouched.
    public func setRemoteURL(repository: URL, name: String, url: String) async throws {
        _ = try await run(["remote", "set-url", name, url], in: repository)
    }

    // MARK: - History

    private static let logFormat = ["%H", "%h", "%an", "%aI", "%D", "%s"].joined(separator: "%x00")
    /// Field order must match `CommitDetailParser.metadataFieldCount`.
    static let commitDetailFormat = [
        "%H", "%h", "%an", "%ae", "%aI", "%P", "%s", "%b"
    ].joined(separator: "%x00")

    static let graphFormat = ["%H", "%h", "%an", "%aI", "%P", "%s"].joined(separator: "%x00")

    /// Union of the selected branch histories. Snapshot hashes avoid races between
    /// loading branch tips and decorating their commits, and cannot act as Git options.
    public func graph(repository: URL, branches: [Branch], limit: Int = 500,
                      knownBranches: [Branch]? = nil) async throws -> CommitGraph {
        guard !branches.isEmpty else { return CommitGraph() }
        for branch in branches {
            let hash = branch.objectName
            guard [40, 64].contains(hash.utf8.count),
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw GitError.unexpectedOutput(reason: "invalid branch tip hash", arguments: ["log"])
            }
        }
        let count = min(max(limit, 1), 10_000)
        async let shallowBoundaries = shallowBoundaryHashes(repository: repository)
        let result = try await run(
            ["log", "--topo-order", "--no-decorate", "--no-show-signature", "--no-notes",
             "--max-count=\(count + 1)", "-z", "--format=\(Self.graphFormat)", "--end-of-options"]
                + Set(branches.map(\.objectName)).sorted() + ["--"],
            in: repository
        )
        let namingBranches: [Branch]
        if let knownBranches {
            namingBranches = knownBranches
        } else {
            namingBranches = try await self.branches(repository: repository)
        }
        let commits = try await CommitGraphParser.parse(result.stdout, branches: branches,
                                                       knownBranches: namingBranches,
                                                       shallowBoundaryHashes: shallowBoundaries)
        return CommitGraph(commits: Array(commits.prefix(count)), hasMore: commits.count > count)
    }

    private func shallowBoundaryHashes(repository: URL) async throws -> Set<String> {
        let shallow = try await run(["rev-parse", "--is-shallow-repository"], in: repository)
        guard shallow.trimmedStdout == "true" else { return [] }
        // Ask Git for the shared file location; linked worktrees and bare clones
        // do not keep it at <working directory>/.git/shallow.
        let path = try await run(["rev-parse", "--path-format=absolute", "--git-path", "shallow"],
                                 in: repository).trimmedStdout
        do {
            let contents = try String(contentsOfFile: path, encoding: .utf8)
            return Set(contents.split(whereSeparator: \.isWhitespace).map(String.init))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A concurrent fetch --unshallow may have removed the file.
            return []
        }
    }

    /// A flat, chronological commit list.
    /// `revisions` restricts which commits are listed, e.g. `["main..HEAD"]` for the
    /// commits on this branch since it left `main`. Empty lists the branch tip's history.
    public func log(worktree: URL, limit: Int = 200, revisions: [String] = []) async throws -> [CommitSummary] {
        let result = try await run(
            ["log", "--max-count=\(limit)", "-z", "--format=\(Self.logFormat)"] + revisions,
            in: worktree,
            acceptableExitCodes: [0, 128]
        )
        // An unborn HEAD exits 128; treat it as an empty history rather than an error.
        guard result.exitCode == 0 else { return [] }

        // `-z` separates commits with NUL and `%x00` separates fields, so the stream is
        // simply six NUL-separated fields per commit.
        let fields = result.stdout
            .split(separator: 0x00, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }

        let formatter = ISO8601DateFormatter()
        var commits: [CommitSummary] = []
        var index = 0
        while index + 5 < fields.count {
            let subject = fields[index + 5].trimmingCharacters(in: .newlines)
            commits.append(
                CommitSummary(
                    hash: fields[index],
                    abbreviatedHash: fields[index + 1],
                    subject: subject,
                    authorName: fields[index + 2],
                    authorDate: formatter.date(from: fields[index + 3]) ?? Date(timeIntervalSince1970: 0),
                    refNames: fields[index + 4]
                )
            )
            index += 6
        }
        return commits
    }

    /// Identity, message and changed files for one commit.
    ///
    /// Files are the first-parent diff (`git diff-tree`), which is what History should
    /// show for a merge: the change relative to the branch being merged into, not a
    /// combined diff. A root commit is compared to the empty tree (`--root`).
    public func commitDetail(worktree: URL, hash: String) async throws -> CommitDetail {
        let metadata = try await run(
            ["log", "-1", "-z", "--format=\(Self.commitDetailFormat)", hash],
            in: worktree
        )
        var detail = try CommitDetailParser.parseMetadata(metadata.stdout)

        var arguments = ["diff-tree", "--no-commit-id", "-r", "-z", "-M", "--name-status"]
        if let parent = detail.parentHashes.first {
            arguments.append(contentsOf: [parent, detail.hash])
        } else {
            arguments.append(contentsOf: ["--root", detail.hash])
        }
        let nameStatus = try await run(arguments, in: worktree)
        detail.files = try CommitDetailParser.parseNameStatus(nameStatus.stdout)
        return detail
    }

    /// Unified diff of one path as introduced by `hash`.
    ///
    /// `--first-parent` matches `commitDetail`'s file list for merge commits. `--format=`
    /// suppresses the commit header so the pane is only the patch, like the Changes tab.
    public func commitDiff(
        worktree: URL,
        hash: String,
        path: String,
        contextLines: Int = 3
    ) async throws -> String {
        let result = try await run(
            [
                "--literal-pathspecs",
                "show",
                "--no-color",
                "--no-ext-diff",
                "--first-parent",
                "--format=",
                "-U\(contextLines)",
                hash,
                "--",
                path
            ],
            in: worktree
        )
        return result.stdoutText
    }

    // MARK: - Execution

    @discardableResult
    func run(
        _ arguments: [String],
        in directory: URL?,
        acceptableExitCodes: Set<Int32> = [0],
        environmentOverrides: [String: String] = [:]
    ) async throws -> GitResult {
        try await runner.run(
            GitCommand(
                arguments,
                workingDirectory: directory,
                environmentOverrides: environmentOverrides,
                acceptableExitCodes: acceptableExitCodes
            )
        )
    }
}

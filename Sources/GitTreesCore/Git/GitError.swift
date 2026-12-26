import Foundation

/// Everything known about a Git invocation that exited non-zero.
///
/// Git failures are ordinary application states, so the full context is preserved:
/// the argument vector, the working directory, the exit code and both output streams.
public struct GitFailure: Sendable, Hashable {
    /// The program that ran, e.g. `git` or `gh`. Used only for display.
    public var program: String
    public var arguments: [String]
    public var workingDirectory: String?
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(
        program: String = "git",
        arguments: [String],
        workingDirectory: String?,
        exitCode: Int32,
        stdout: String,
        stderr: String
    ) {
        self.program = program
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    /// `git worktree add …` — for showing the user what actually ran.
    public var commandLine: String {
        ([program] + arguments).joined(separator: " ")
    }

    /// The program's own message, preferring stderr and falling back to stdout.
    public var message: String {
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty { return err }
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { return out }
        return "\(program) exited with status \(exitCode)."
    }
}

/// An error that wraps a failed external-command invocation. Both `GitError` and
/// `GitHubError` adopt it so `PresentableError` can surface either uniformly.
public protocol CommandExecutionError {
    var failure: GitFailure? { get }
}

public enum GitError: Error, LocalizedError, Sendable {
    /// The configured git executable is missing or not executable.
    case executableNotFound(path: String)
    /// `Process.run()` itself failed.
    case launchFailed(arguments: [String], reason: String)
    /// Git ran and exited with an unacceptable status.
    case commandFailed(GitFailure)
    /// The chosen directory is not inside a Git repository.
    case notARepository(path: String)
    /// Creating a new workspace folder failed before Git ran.
    case couldNotCreateDirectory(path: String, reason: String)
    /// A proposed branch or tag name is not a valid Git reference name.
    case invalidReferenceName(name: String)
    /// Git's machine-readable output did not match the documented format.
    case unexpectedOutput(reason: String, arguments: [String])
    /// A destructive operation was already running against the same worktree.
    case operationInProgress(path: String)
    /// The branch or upstream changed after the operation was reviewed.
    case branchIntegrationSelectionChanged
    case worktreeCheckoutIncomplete(path: String, reason: String, cleanup: String)
    case conflictSelectionChanged(String)
    case unsafeDiscardPath(String)
    case renameSelectionChanged(String)
    case renameSourceOccupied(String)
    case unsafeStashDeletion
    case stashCreationUnidentified
    case stashTransferUnavailable
    case pushRequiresBranch
    case pushSelectionChanged
    case pushUpstreamUnavailable
    case forcePushDestinationUnavailable
    case forcePushSelectionChanged
    /// A transfer of uncommitted changes was asked for in a worktree that has none.
    case noLocalChanges(path: String)
    /// A stash that was removed before an operation began.
    case stashUnavailable(String)
    /// A transfer of uncommitted changes could not be finished. Nothing is lost — the
    /// changes are in the stash commit named here — but the user has to place them.
    case changesLeftInStash(stash: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let path):
            return "Git was not found at \(path)."
        case .launchFailed(let arguments, let reason):
            return "Could not run git \(arguments.joined(separator: " ")): \(reason)"
        case .commandFailed(let failure):
            return failure.message
        case .notARepository(let path):
            return "\(path) is not inside a Git repository."
        case .couldNotCreateDirectory(let path, let reason):
            return "Could not create \(path): \(reason)"
        case .invalidReferenceName(let name):
            return "“\(name)” is not a valid branch or tag name."
        case .unexpectedOutput(let reason, _):
            return "Unexpected output from git: \(reason)"
        case .operationInProgress(let path):
            return "Another operation is already running in \(path)."
        case .branchIntegrationSelectionChanged:
            return "The checked-out branch or the selected base’s upstream has changed. Refresh and review the branches before trying again."
        case .worktreeCheckoutIncomplete(let path, let reason, let cleanup):
            return "Could not finish checking out the branch at \(path). Review that location before retrying.\n\n\(reason)\n\nCleanup failed: \(cleanup)"
        case .conflictSelectionChanged(let path):
            return "“\(path)” is no longer conflicted. Refresh Changes and review the file."
        case .unsafeDiscardPath(let path):
            return "GitTrees can only discard individual files. Review “\(path)” separately."
        case .renameSelectionChanged(let path):
            return "The rename for “\(path)” has changed. Refresh Changes and review it before discarding."
        case .renameSourceOccupied(let path):
            return "GitTrees could not safely restore the rename at “\(path)”. Move any replacement file out of the way or undo the rename in Git."
        case .unsafeStashDeletion:
            return "GitTrees could not safely remove this stash. Refresh the stash list and review it in Git."
        case .stashCreationUnidentified:
            return "Git finished stashing, but GitTrees could not identify the new entry. Refresh the stash list before trying again."
        case .stashTransferUnavailable:
            return "Git reported saving the changes, but the temporary stash is no longer listed. Refresh the stash list before trying again."
        case .pushRequiresBranch:
            return "Check out a branch before pushing this worktree."
        case .pushSelectionChanged:
            return "The checked-out branch has changed. Refresh Changes and review the branch before pushing."
        case .pushUpstreamUnavailable:
            return "GitTrees requires a single upstream branch with a configured remote. Review the branch’s upstream configuration."
        case .forcePushDestinationUnavailable:
            return "Force push requires one configured push destination and a fetched remote branch to review."
        case .forcePushSelectionChanged:
            return "The branch, its tip or the push remote changed. Reopen Force Push and review the destination."
        case .noLocalChanges(let path):
            return "There are no uncommitted changes in \(path) to move."
        case .stashUnavailable(let commit):
            return "Stash \(commit.prefix(7)) is no longer in the stash list."
        case .changesLeftInStash(let stash, let reason):
            return "\(reason)\n\nNothing was lost: the changes are in stash \(String(stash.prefix(7)))."
        }
    }

    public var failureReason: String? {
        switch self {
        case .commandFailed(let failure):
            return failure.commandLine
        case .unexpectedOutput(_, let arguments):
            return (["git"] + arguments).joined(separator: " ")
        default:
            return nil
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .executableNotFound:
            return "Install the Xcode Command Line Tools, or set a different git path in Settings."
        case .notARepository:
            return "Choose a directory that is inside a Git repository."
        case .couldNotCreateDirectory:
            return "Choose a different folder name, or a parent directory you can write to."
        case .changesLeftInStash(let stash, _):
            return "Recover them with: git stash apply \(String(stash.prefix(7)))"
        default:
            return nil
        }
    }

    /// The underlying failure, when this error came from a non-zero exit.
    public var failure: GitFailure? {
        if case .commandFailed(let failure) = self { return failure }
        return nil
    }
}

extension GitError: CommandExecutionError {}

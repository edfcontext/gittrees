import Foundation

public struct DashboardRepository: Identifiable, Sendable {
    public let path: URL
    public var id: String { path.path }
    public var lastActivity: Date?
    public var dirty: [String] = []
    public var unmerged: [String] = []
    public var issues: [String] = []
}

extension GitClient {
    package func dashboardRepositories(at paths: [URL]) async throws -> (repositories: [DashboardRepository], issues: [String]) {
        var repositories: [DashboardRepository] = []
        var issues: [String] = []
        for path in paths {
            try Task.checkCancellation()
            do {
                let repository = try await dashboardRepository(at: path)
                repositories.append(repository)
                issues += repository.issues.map { "\(path.path): \($0)" }
            } catch {
                issues.append("\(path.path): \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        return (repositories, issues)
    }

    public func dashboardRepository(at path: URL) async throws -> DashboardRepository {
        var summary = DashboardRepository(path: path)
        let trees = try await worktrees(repository: path)
        guard let main = trees.first,
              main.path.resolvingSymlinksInPath().path == path.resolvingSymlinksInPath().path else {
            throw GitError.notARepository(path: path.path)
        }
        let mainHead = try await headCommit(worktree: path)
        for tree in trees where !tree.isBare {
            try Task.checkCancellation()
            if tree.isWorkingCopyAvailable {
                do {
                    let activity = try await worktreeActivity(worktree: tree.path)
                    if activity.isDirty { summary.dirty.append(tree.displayName) }
                    if let date = activity.lastActivityAt, date > (summary.lastActivity ?? .distantPast) {
                        summary.lastActivity = date
                    }
                } catch {
                    try Task.checkCancellation()
                    summary.issues.append("\(tree.displayName) activity: \(error.localizedDescription)")
                }
            } else {
                summary.issues.append("\(tree.displayName) is unavailable.")
            }
            guard !tree.isMain, let head = tree.head, head.contains(where: { $0 != "0" }) else { continue }
            do {
                if let mainHead {
                    let result = try await run(["merge-base", "--is-ancestor", head, mainHead],
                                               in: path, acceptableExitCodes: [0, 1])
                    if result.exitCode == 0 { continue }
                }
                summary.unmerged.append(tree.displayName)
            } catch {
                try Task.checkCancellation()
                summary.issues.append("\(tree.displayName) merge status: \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        return summary
    }
}
